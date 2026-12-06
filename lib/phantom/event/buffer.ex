defmodule Phantom.Event.Buffer do
  @moduledoc false
  # The recent events of emit-only types, on every node. An emit is stored on
  # the emitting node and sent to the others with `Group.dispatch/3`, to the
  # Group process group every node's Buffer joins. Each event is keyed by when and where it was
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
  #   A-)B: Group dispatch
  #   B->>B: insert
  #   B-)S: {:phantom_event, router, name}
  #   S->>B: fetch after its cursor
  # ```

  use GenServer

  @compile {:no_warn_undefined, Group}

  @available Code.ensure_loaded?(Group)
  @table __MODULE__
  @counts Module.concat(__MODULE__, Counts)
  @registry Phantom.Event.Registry
  @default_size 1_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Store an event on every node and wake the type's subscriptions."
  def publish(router, name, occurrence) do
    GenServer.call(__MODULE__, {:publish, router, name, occurrence})
  end

  @doc "End every subscription to the type, on every node."
  def terminate(router, name, error) do
    GenServer.call(__MODULE__, {:terminate, router, name, error})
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
    :ets.new(@table, [:named_table, :protected, :ordered_set, read_concurrency: true])
    :ets.new(@counts, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, nil, {:continue, :join}}
  end

  @impl GenServer
  def handle_continue(:join, state) do
    join()
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:publish, router, name, occurrence}, _from, state) do
    key = new_key()
    insert(router, name, key, occurrence)
    dispatch({:insert, router, name, key, occurrence})
    {:reply, :ok, state}
  end

  def handle_call({:terminate, router, name, error}, _from, state) do
    notify(router, name, {:phantom_event_terminate, router, name, error})
    dispatch({:terminate, router, name, error})
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({__MODULE__, origin, message}, state) do
    if origin != node(), do: apply_message(message)
    {:noreply, state}
  end

  # Group's memberships end with the process that owns them; join the next.
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state),
    do: {:noreply, state, {:continue, :join}}

  def handle_info(:join, state), do: {:noreply, state, {:continue, :join}}

  # Every node in the cluster hears every emit, including for routers that
  # only some nodes have, such as during a rolling deploy.
  defp apply_message({:insert, router, name, key, occurrence}) do
    if Code.ensure_loaded?(router) and function_exported?(router, :__phantom__, 1),
      do: insert(router, name, key, occurrence)
  end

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
    @group Phantom.Group
    @members "phantom/events"
    @rejoin_interval to_timeout(second: 1)

    defp join do
      with {:ok, _pid, _ref} <- Group.monitor_generation(@group),
           :ok <- Group.join(@group, @members) do
        :ok
      else
        _ -> retry_join()
      end
    catch
      :exit, _reason -> retry_join()
    end

    defp retry_join, do: Process.send_after(self(), :join, @rejoin_interval)

    # While this node is out of the group, other nodes miss what is sent, but
    # this node's buffer keeps the event.
    defp dispatch(message), do: Group.dispatch(@group, @members, {__MODULE__, node(), message})
  else
    defp join, do: :ok
    defp dispatch(_message), do: :ok
  end
end
