defmodule Phantom.Event.Buffer do
  @moduledoc false
  # The recent events of emit-only types, on every node. An emit is stored on
  # the emitting node and sent to the others through the PubSub that
  # `Phantom.Tracker` runs on. Each event is keyed by when and where it was
  # emitted, so a cursor means the same position on every node, and a client
  # can poll or stream from any of them.
  #
  # Storing an event, or ending a type's subscriptions, notifies the local
  # streams and webhook subscriptions registered for the type.
  #
  # ```mermaid
  # sequenceDiagram
  #   participant App
  #   participant A as Buffer (node A)
  #   participant B as Buffer (node B)
  #   participant S as Stream (node B)
  #   App->>A: publish
  #   A->>A: insert, evict the oldest past the bound
  #   A-)B: PubSub broadcast
  #   B->>B: insert
  #   B-)S: {:phantom_event, router, name}
  #   S->>B: fetch after its cursor
  # ```

  use GenServer

  @available Code.ensure_loaded?(Phoenix.PubSub)
  @table __MODULE__
  @counts Module.concat(__MODULE__, Counts)
  @topic "phantom:events"
  @registry Phantom.Event.Registry
  @default_size 1_000
  @resubscribe_interval to_timeout(second: 1)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Store an event on every node and wake the type's subscriptions."
  def publish(router, name, occurrence) do
    GenServer.call(__MODULE__, {:publish, router, name, occurrence})
  end

  @doc "End every subscription to the type, on every node."
  def terminate(router, name, error) do
    GenServer.call(__MODULE__, {:terminate, router, name, error})
  end

  @doc "Receive other nodes' events through `pubsub`."
  def listen(pubsub) do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, {:listen, pubsub}), else: :ok
  end

  @doc "Register the calling process for the type's notifications."
  def subscribe(router, name), do: Registry.register(@registry, {router, name}, nil)

  @doc """
  The events after `cursor` that `:match` accepts, oldest first, as a batch.

  A `nil` cursor is the current position. A cursor older than the buffer, or
  than `:max_age_ms`, starts from there and sets `truncated`.
  """
  def fetch(router, name, nil, _opts) do
    %{events: [], cursor: encode(head(router, name)), has_more: false, truncated: false}
  end

  def fetch(router, name, cursor, opts) do
    case decode(cursor) do
      {:ok, key} -> fetch_after(router, name, key, opts)
      :error -> %{events: [], cursor: encode(now_key()), has_more: false, truncated: true}
    end
  end

  defp fetch_after(router, name, key, opts) do
    {start, truncated} =
      {key, false}
      |> at_least(floor(router, name))
      |> at_least(age_key(Keyword.get(opts, :max_age_ms)))

    match = Keyword.get(opts, :match, fn _ -> true end)
    max_events = Keyword.fetch!(opts, :max_events)

    {events, last, has_more} =
      router
      |> keys_after(name, start)
      |> take_matching(match, max_events)

    %{events: events, cursor: encode(last || start), has_more: has_more, truncated: truncated}
  end

  defp at_least({key, truncated}, nil), do: {key, truncated}
  defp at_least({key, _truncated}, floor) when floor > key, do: {floor, true}
  defp at_least(acc, _floor), do: acc

  defp age_key(nil), do: nil
  defp age_key(max_age_ms), do: {System.os_time(:microsecond) - max_age_ms * 1_000, 0, 0}

  defp keys_after(router, name, start) do
    :ets.select(@table, [
      {{{router, name, :"$1"}, :"$2"}, [{:>, :"$1", {:const, start}}], [{{:"$1", :"$2"}}]}
    ])
  end

  # Examined events advance the position even when they don't match, so the
  # next fetch doesn't look at them again.
  defp take_matching(rows, match, max_events) do
    Enum.reduce_while(rows, {[], nil, false}, fn {key, occurrence}, {events, last, _more} ->
      cond do
        length(events) == max_events ->
          {:halt, {events, last, true}}

        match.(occurrence) ->
          {:cont, {[%{occurrence | cursor: encode(key)} | events], key, false}}

        true ->
          {:cont, {events, key, false}}
      end
    end)
    |> then(fn {events, last, more} -> {Enum.reverse(events), last, more} end)
  end

  defp head(router, name) do
    # Erlang orders tuples by size first, so a 4-tuple sorts after every
    # 3-tuple key and a 1-tuple before them.
    case :ets.prev(@table, {router, name, {0, 0, 0, 0}}) do
      {^router, ^name, key} -> key
      _ -> now_key()
    end
  end

  defp floor(router, name) do
    case :ets.lookup(@counts, {router, name}) do
      [{_, _count, floor}] -> floor
      [] -> nil
    end
  end

  defp now_key, do: {System.os_time(:microsecond), 0, 0}

  defp new_key,
    do:
      {System.os_time(:microsecond), System.unique_integer([:positive, :monotonic]),
       :erlang.phash2(node())}

  @doc false
  def encode({us, seq, origin}), do: "#{us}-#{seq}-#{origin}"

  @doc false
  def decode(cursor) when is_binary(cursor) do
    with [us, seq, origin] <- String.split(cursor, "-"),
         {us, ""} <- Integer.parse(us),
         {seq, ""} <- Integer.parse(seq),
         {origin, ""} <- Integer.parse(origin) do
      {:ok, {us, seq, origin}}
    else
      _ -> :error
    end
  end

  def decode(_cursor), do: :error

  @impl GenServer
  def init(nil) do
    # A PubSub's registry links to its subscribers, so its exit must not stop
    # this process.
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :protected, :ordered_set, read_concurrency: true])
    :ets.new(@counts, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, MapSet.new()}
  end

  @impl GenServer
  def handle_call({:publish, router, name, occurrence}, _from, pubsubs) do
    key = new_key()
    insert(router, name, key, occurrence)
    broadcast(pubsubs, {:insert, router, name, key, occurrence})
    {:reply, :ok, pubsubs}
  end

  def handle_call({:terminate, router, name, error}, _from, pubsubs) do
    notify(router, name, {:phantom_event_terminate, router, name, error})
    broadcast(pubsubs, {:terminate, router, name, error})
    {:reply, :ok, pubsubs}
  end

  def handle_call({:listen, pubsub}, _from, pubsubs) do
    subscribe_pubsub(pubsub)
    {:reply, :ok, MapSet.put(pubsubs, pubsub)}
  end

  @impl GenServer
  def handle_info({__MODULE__, origin, message}, pubsubs) do
    if origin != node(), do: apply_message(message)
    {:noreply, pubsubs}
  end

  # A PubSub went down; subscribe again once it is back.
  def handle_info({:EXIT, _pid, _reason}, pubsubs) do
    Process.send_after(self(), :resubscribe, @resubscribe_interval)
    {:noreply, pubsubs}
  end

  def handle_info(:resubscribe, pubsubs) do
    if not Enum.all?(pubsubs, &subscribe_pubsub/1),
      do: Process.send_after(self(), :resubscribe, @resubscribe_interval)

    {:noreply, pubsubs}
  end

  defp apply_message({:insert, router, name, key, occurrence}),
    do: insert(router, name, key, occurrence)

  defp apply_message({:terminate, router, name, error}),
    do: notify(router, name, {:phantom_event_terminate, router, name, error})

  defp insert(router, name, key, occurrence) do
    :ets.insert(@table, {{router, name, key}, occurrence})
    count = :ets.update_counter(@counts, {router, name}, {2, 1}, {{router, name}, 0, nil})
    if count > size(router), do: evict_oldest(router, name)
    notify(router, name, {:phantom_event, router, name})
  end

  defp evict_oldest(router, name) do
    with {^router, ^name, key} = oldest <- :ets.next(@table, {router, name, {-1}}) do
      :ets.delete(@table, oldest)
      :ets.update_counter(@counts, {router, name}, {2, -1})
      :ets.update_element(@counts, {router, name}, {3, key})
    end
  end

  defp size(router) do
    Keyword.get(router.__phantom__(:info).event_options, :buffer_size, @default_size)
  end

  defp notify(router, name, message) do
    Registry.dispatch(@registry, {router, name}, fn entries ->
      for {pid, _value} <- entries, do: send(pid, message)
    end)
  end

  if @available do
    # Subscribing twice would deliver every event twice.
    defp subscribe_pubsub(pubsub) do
      Phoenix.PubSub.unsubscribe(pubsub, @topic)
      Phoenix.PubSub.subscribe(pubsub, @topic) == :ok
    rescue
      ArgumentError -> false
    end

    # While a PubSub is down, other nodes miss what is sent through it, but
    # this node's buffer keeps the event.
    defp broadcast(pubsubs, message) do
      Enum.each(pubsubs, fn pubsub ->
        try do
          Phoenix.PubSub.broadcast_from(pubsub, self(), @topic, {__MODULE__, node(), message})
        rescue
          ArgumentError -> :ok
        end
      end)
    end
  else
    defp subscribe_pubsub(_pubsub), do: true
    defp broadcast(_pubsubs, _message), do: :ok
  end
end
