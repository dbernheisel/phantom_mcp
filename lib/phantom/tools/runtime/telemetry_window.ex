defmodule Phantom.Tools.Runtime.TelemetryWindow do
  @moduledoc false

  # Holds one `:telemetry` handler for as long as `runtime_telemetry` listens.
  # Its registered name makes it one at a time per node. It's linked to the
  # collector and traps exits, so it detaches the handler however the collector
  # ends. If it's killed itself, its table goes with it, and the handler
  # detaches itself on the next event.
  #
  # stateDiagram-v2
  #   [*] --> Listening: init attaches the handler
  #   Listening --> Finished: finish, or the collector exits
  #   Finished --> [*]: detached, then the table is deleted
  #
  # The handler runs in the process that emitted the event. It does the same
  # small work for each: takes a number, picks a few names out of the metadata
  # and writes one row, up to `max_events` rows. It never keeps params, SQL,
  # job arguments, a request's path, or any other metadata.

  use GenServer

  # Longer names are shown as "*". A route, a table or a host is shorter.
  @max_name 255
  @max_url 4_096

  @verbs Map.new(~w[GET HEAD POST PUT PATCH DELETE OPTIONS CONNECT TRACE], &{&1, &1})
         |> Map.merge(
           Map.new(~w[get head post put patch delete options trace]a, fn verb ->
             {verb, verb |> to_string() |> String.upcase()}
           end)
         )

  @doc "Starts listening, linked to the caller, which gets `{pid, :full}` at `max_events`."
  def start_link(events, max_events),
    do: GenServer.start_link(__MODULE__, {events, max_events, self()}, name: __MODULE__)

  @doc """
  Detaches the handler and returns the samples, in the order they came:
  `{number, section, name, duration, queue_time, failed?}`, with native times.
  """
  def finish(window) do
    table = GenServer.call(window, :detach)
    samples = :ets.tab2list(table)
    GenServer.stop(window)
    Enum.sort(samples)
  end

  @impl GenServer
  def init({events, max_events, collector}) do
    Process.flag(:trap_exit, true)
    id = {__MODULE__, make_ref()}

    config = %{
      id: id,
      window: self(),
      collector: collector,
      table: :ets.new(__MODULE__, [:public, :set, write_concurrency: true]),
      counter: :atomics.new(1, signed: false),
      max: max_events
    }

    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, config)
    {:ok, config}
  end

  @impl GenServer
  def handle_call(:detach, _from, config) do
    :telemetry.detach(config.id)
    {:reply, config.table, config}
  end

  @impl GenServer
  def terminate(_reason, config), do: :telemetry.detach(config.id)

  @doc false
  # The `:telemetry` handler callback.
  def handle_event(event, measurements, metadata, config) do
    with {section, name, duration, queue_time, failed?} when is_integer(duration) <-
           sample(event, measurements, metadata) do
      number = :atomics.add_get(config.counter, 1, 1)
      record(number, {number, section, name, duration, queue_time, failed?}, config)
    end

    :ok
  end

  defp record(number, sample, %{max: max} = config) when number <= max do
    :ets.insert(config.table, sample)
  catch
    # The table is gone, so the window is over. Raising would do the same, but
    # log an error for an event that happened to come late.
    :error, :badarg -> :telemetry.detach(config.id)
  end

  defp record(number, _sample, %{max: max} = config) when number == max + 1,
    do: send(config.collector, {config.window, :full})

  defp record(_number, _sample, _config), do: :ok

  ## Samples

  defp sample(
         [:phoenix, :router_dispatch, outcome],
         times,
         %{conn: %{method: method}} = metadata
       ),
       do:
         {"requests", {verb(method), name(metadata[:route])}, times[:duration], nil,
          raised?(outcome)}

  defp sample(
         [:phoenix, :live_view, callback, outcome],
         times,
         %{socket: %{view: view}} = metadata
       ),
       do:
         {"live_view", {view, callback, client_event(metadata)}, times[:duration], nil,
          raised?(outcome)}

  defp sample(
         [:phoenix, :live_component, callback, outcome],
         times,
         %{component: module} = metadata
       ),
       do:
         {"live_view", {module, callback, client_event(metadata)}, times[:duration], nil,
          raised?(outcome)}

  defp sample([:phoenix, :channel_joined], times, %{socket: %{channel: channel}} = metadata),
    do: {"channels", {channel, :join}, times[:duration], nil, metadata[:result] == :error}

  defp sample([:phoenix, :channel_handled_in], times, %{socket: %{channel: channel}} = metadata),
    do: {"channels", {channel, client_event(metadata)}, times[:duration], nil, false}

  defp sample([:oban, :job, outcome], times, %{job: %{worker: worker, queue: queue}}),
    do:
      {"oban", {name(worker), name(queue)}, times[:duration], times[:queue_time],
       raised?(outcome)}

  defp sample(
         [:finch, :request, outcome],
         times,
         %{request: %{method: method, host: host}} = metadata
       ),
       do:
         {"http", {verb(method), name(host)}, times[:duration], nil,
          raised?(outcome) or failed?(metadata[:result])}

  defp sample([:tesla, :request, outcome], times, %{env: %{method: method, url: url}} = metadata),
    do:
      {"http", {verb(method), host(url)}, times[:duration], nil,
       raised?(outcome) or is_map_key(metadata, :error)}

  # An Ecto repo's query event, whose name starts with the repo's own prefix.
  defp sample(_event, %{total_time: total} = times, %{repo: repo, source: source} = metadata),
    do:
      {"ecto", {repo, source && name(source)}, total, times[:queue_time],
       failed?(metadata[:result])}

  defp sample(_event, _measurements, _metadata), do: nil

  defp raised?(outcome), do: outcome == :exception

  defp failed?({:error, _reason}), do: true
  # Finch.stream/5, which Req uses, returns its accumulator too.
  defp failed?({:error, _reason, _acc}), do: true
  defp failed?(_result), do: false

  defp verb(method), do: Map.get(@verbs, method, "*")

  defp client_event(%{event: event}), do: name(event)
  defp client_event(_metadata), do: nil

  # A copy, so that a short name doesn't keep the large binary it was cut from.
  defp name(name) when is_binary(name) and byte_size(name) <= @max_name, do: :binary.copy(name)
  defp name(_name), do: "*"

  defp host(url) when is_binary(url) and byte_size(url) <= @max_url, do: name(URI.parse(url).host)
  defp host(_url), do: "*"
end
