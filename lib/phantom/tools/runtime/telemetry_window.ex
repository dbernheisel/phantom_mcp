defmodule Phantom.Tools.Runtime.TelemetryWindow do
  @moduledoc false

  # Holds the `:telemetry` handlers for as long as `runtime_telemetry` or
  # `runtime_metrics` listens. Its registered name, one for each of them, makes
  # that one at a time per node. It's linked to the collector and traps exits,
  # so it detaches the handlers however the collector ends. If it's killed
  # itself, its table goes with it, and each handler detaches itself on the next
  # event that gives it a sample.
  #
  # stateDiagram-v2
  #   [*] --> Listening: init attaches the handlers
  #   Listening --> Finished: finish, or the collector exits
  #   Finished --> [*]: detached, then the table is deleted
  #
  # A handler runs in the process that emitted the event. It does the same
  # small work for each: its sampler, called with the event, its measurements
  # and its metadata, returns a list of samples, and each takes a number and
  # is written as one row, up to `max_events` rows.
  #
  # `sample/3` is the sampler of `runtime_telemetry`. It picks a few names out
  # of the metadata, and never keeps params, SQL, job arguments, a request's
  # path, or any other metadata.

  use GenServer

  # Longer names are shown as "*". A route, a table or a host is shorter.
  @max_name 255

  @verbs ~w[GET HEAD POST PUT PATCH DELETE OPTIONS CONNECT TRACE]

  @doc """
  Listens for `window_ms`, or until there are `max_events` samples.

  Takes `{event, sampler}` pairs. Returns the samples in the order they came,
  and after how many milliseconds it was full, or nil. Returns `:busy` when a
  window named `name` is already listening on this node.
  """
  def listen(samplers, window_ms, max_events, name \\ __MODULE__) do
    case start_link(samplers, max_events, name) do
      {:ok, window} ->
        started = System.monotonic_time(:millisecond)
        full? = wait(window, window_ms)
        elapsed = System.monotonic_time(:millisecond) - started
        {:ok, finish(window), if(full?, do: elapsed)}

      {:error, {:already_started, _pid}} ->
        :busy
    end
  end

  @doc "Starts listening, linked to the caller, which gets `{pid, :full}` at `max_events`."
  def start_link(samplers, max_events, name \\ __MODULE__),
    do: GenServer.start_link(__MODULE__, {samplers, max_events, name, self()}, name: name)

  defp wait(window, window_ms) do
    receive do
      {^window, :full} -> true
    after
      window_ms -> false
    end
  end

  defp finish(window) do
    table = GenServer.call(window, :detach)
    samples = :ets.tab2list(table)
    GenServer.stop(window)
    for {_number, sample} <- List.keysort(samples, 0), do: sample
  end

  @impl GenServer
  def init({samplers, max_events, name, collector}) do
    Process.flag(:trap_exit, true)
    ref = make_ref()

    config = %{
      window: self(),
      collector: collector,
      table: :ets.new(__MODULE__, [:public, :set, write_concurrency: true]),
      counter: :atomics.new(1, signed: false),
      max: max_events
    }

    # A handler for each event, so that an event copies only its own sampler.
    ids =
      for {event, sampler} <- samplers do
        id = {name, {ref, event}}
        config = Map.merge(config, %{id: id, sampler: sampler})
        :ok = :telemetry.attach(id, event, &__MODULE__.handle_event/4, config)
        id
      end

    {:ok, %{ids: ids, table: config.table}}
  end

  @impl GenServer
  def handle_call(:detach, _from, state) do
    detach(state)
    {:reply, state.table, state}
  end

  @impl GenServer
  def terminate(_reason, state), do: detach(state)

  defp detach(state), do: Enum.each(state.ids, &:telemetry.detach/1)

  @doc false
  # The `:telemetry` handler callback.
  def handle_event(event, measurements, metadata, config) do
    for sample <- config.sampler.(event, measurements, metadata) do
      number = :atomics.add_get(config.counter, 1, 1)
      record(number, sample, config)
    end

    :ok
  end

  defp record(number, sample, %{max: max} = config) when number <= max do
    :ets.insert(config.table, {number, sample})
  catch
    # The table is gone, so the window is over. Raising would do the same, but
    # log an error for an event that happened to come late.
    :error, :badarg -> :telemetry.detach(config.id)
  end

  defp record(number, _sample, %{max: max} = config) when number == max + 1,
    do: send(config.collector, {config.window, :full})

  defp record(_number, _sample, _config), do: :ok

  ## Samples

  @doc """
  What `runtime_telemetry` keeps of an event, with native times:
  `{section, name, duration, queue_time, failed?}`.
  """
  def sample(event, measurements, metadata) do
    case timing(event, measurements, metadata) do
      {_section, _name, duration, _queue_time, _failed?} = sample when is_integer(duration) ->
        [sample]

      _nothing_timed ->
        []
    end
  end

  defp timing(
         [:phoenix, :router_dispatch, outcome],
         times,
         %{conn: %{method: method}} = metadata
       ),
       do:
         {"requests", {verb(method), name(metadata[:route])}, times[:duration], nil,
          raised?(outcome)}

  defp timing(
         [:phoenix, :live_view, callback, outcome],
         times,
         %{socket: %{view: view}} = metadata
       ),
       do:
         {"live_view", {view, callback, client_event(metadata)}, times[:duration], nil,
          raised?(outcome)}

  defp timing(
         [:phoenix, :live_component, callback, outcome],
         times,
         %{component: module} = metadata
       ),
       do:
         {"live_view", {module, callback, client_event(metadata)}, times[:duration], nil,
          raised?(outcome)}

  defp timing([:phoenix, :channel_joined], times, %{socket: %{channel: channel}} = metadata),
    do: {"channels", {channel, :join}, times[:duration], nil, metadata[:result] == :error}

  defp timing([:phoenix, :channel_handled_in], times, %{socket: %{channel: channel}} = metadata),
    do: {"channels", {channel, client_event(metadata)}, times[:duration], nil, false}

  defp timing([:oban, :job, outcome], times, %{job: %{worker: worker, queue: queue}}),
    do:
      {"oban", {name(worker), name(queue)}, times[:duration], times[:queue_time],
       raised?(outcome)}

  defp timing(
         [:finch, :request, outcome],
         times,
         %{request: %{method: method, host: host}} = metadata
       ),
       do:
         {"http", {verb(method), name(host)}, times[:duration], nil,
          raised?(outcome) or failed?(metadata[:result])}

  # An Ecto repo's query event, whose name starts with the repo's own prefix.
  defp timing(_event, %{total_time: total} = times, %{repo: repo, source: source} = metadata),
    do:
      {"ecto", {repo, source && name(source)}, total, times[:queue_time],
       failed?(metadata[:result])}

  defp timing(_event, _measurements, _metadata), do: nil

  defp raised?(outcome), do: outcome == :exception

  defp failed?({:error, _reason}), do: true
  # Finch.stream/5, which Req uses, returns its accumulator too.
  defp failed?({:error, _reason, _acc}), do: true
  defp failed?(_result), do: false

  defp verb(method) when method in @verbs, do: method
  defp verb(_method), do: "*"

  defp client_event(%{event: event}), do: name(event)
  defp client_event(_metadata), do: nil

  # A copy, so that a short name doesn't keep the large binary it was cut from.
  defp name(name) when is_binary(name) and byte_size(name) <= @max_name, do: :binary.copy(name)
  defp name(_name), do: "*"
end
