defmodule Phantom.Tools.Runtime.BroadwayBuffer do
  @moduledoc """
  Counts what the [Broadway](https://hexdocs.pm/broadway) pipelines on this node
  did in the last 10 minutes. Add it to your application's supervision tree, before
  your pipelines:

      children = [
        # ...
        Phantom.Tools.Runtime.BroadwayBuffer,
        MyApp.Pipeline
      ]

  The `runtime_broadway` tool of `Phantom.Tools.Runtime` and the dashboard's
  Broadway page read it. Without it, they show each pipeline's stages, but not how
  many messages those handle and fail, how long they take, and how busy they are.

  It attaches one `:telemetry` handler to Broadway's events. The handler runs in the
  process that emitted the event, once for each message and once or twice for each
  group of messages a stage takes, and adds to the current minute of its stage: how
  many messages there were and how many failed, how long the stage worked, and a
  random sample of how long a message or a batch took, for the percentiles.

  It never keeps a message, its data or its metadata, or your pipeline's context.

  It never grows past its limits: 10 minutes, `:max_stages` and, for each minute,
  `:max_samples`. With the defaults, a stage takes up to about 13 KB, and all of
  them about 6.5 MB.

  Options:

  - `:max_stages` - stages kept, of all pipelines together. The events of any more
    are only counted, until one has had no events for 10 minutes. Default `500`.
  - `:max_samples` - times kept for the percentiles of each stage and minute.
    Default `100`.
  - `:name` - the buffer's name, for more than one. Default
    `Phantom.Tools.Runtime.BroadwayBuffer`.

  ```mermaid
  stateDiagram-v2
    [*] --> Listening: init attaches the telemetry handler
    Listening --> Listening: a stage works (written by the handler, not this process)
    Listening --> Listening: every minute, deletes what is older than 10 minutes
    Listening --> [*]: terminate detaches the handler
  ```
  """

  # The table's rows, where a stage is `{pipeline, kind, key}`:
  #
  # - `{:buffer, clock, started}`
  # - `{{:stage, stage}, minute}`: a stage, and the last minute it had an event.
  # - `{{:counts, stage, minute}, messages, failed, worked}`: `worked` is in native time.
  # - `{{:times, stage, minute}, bucket}`: a `Bucket` of native times.
  # - `{{:missed, :max_stages, minute}, count}`: events there was no room for.

  use GenServer

  alias Phantom.Tools.Runtime.MetricsBuffer.Bucket

  @minute to_timeout(minute: 1)
  @minutes 10

  @default_stages 500
  @default_samples 100

  @events [
    [:broadway, :processor, :stop],
    [:broadway, :processor, :message, :stop],
    [:broadway, :processor, :message, :exception],
    [:broadway, :batcher, :start],
    [:broadway, :batcher, :stop],
    [:broadway, :batch_processor, :stop]
  ]

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc false
  # The figures of each stage that had an event in the window, for how many
  # milliseconds of it the buffer has listened, and how many events there was no room
  # for. `:error` when no buffer of that name is running on this node.
  def read(name) do
    # Without the row, the buffer is still starting.
    with true <- :ets.whereis(name) != :undefined,
         [{:buffer, clock, started}] <- :ets.lookup(name, :buffer) do
      now = clock.()
      oldest = oldest(now)

      {:ok,
       %{
         stages: stages(name, oldest),
         listened_ms: now - max(started, oldest * @minute),
         missed: missed(name, oldest)
       }}
    else
      _not_running -> :error
    end
  catch
    # The buffer stopped while we read.
    :error, :badarg -> :error
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)
    # Tests pass a clock of their own.
    clock = Keyword.get(opts, :clock, &__MODULE__.now/0)

    :ets.new(name, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
    :ets.insert(name, {:buffer, clock, clock.()})
    id = {__MODULE__, name, make_ref()}

    config = %{
      id: id,
      # Not the name: a handler left by a killed buffer must not write to the next one's table.
      table: :ets.whereis(name),
      clock: clock,
      stages: :atomics.new(1, signed: true),
      max_stages: Keyword.get(opts, :max_stages, @default_stages),
      max_samples: Keyword.get(opts, :max_samples, @default_samples)
    }

    :ok = :telemetry.attach_many(id, @events, &__MODULE__.handle_event/4, config)
    schedule_prune()
    {:ok, config}
  end

  @impl GenServer
  def handle_info(:prune, config) do
    prune(config)
    schedule_prune()
    {:noreply, config}
  end

  def handle_info(_message, config), do: {:noreply, config}

  @impl GenServer
  def terminate(_reason, config), do: :telemetry.detach(config.id)

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp schedule_prune, do: Process.send_after(self(), :prune, @minute)

  defp prune(%{table: table} = config) do
    old = [{:<, :"$1", oldest(config.clock.())}]
    :ets.select_delete(table, [{{{:counts, :_, :"$1"}, :_, :_, :_}, old, [true]}])
    :ets.select_delete(table, [{{{:_, :_, :"$1"}, :_}, old, [true]}])
    deleted = :ets.select_delete(table, [{{{:stage, :_}, :"$1"}, old, [true]}])
    :atomics.sub(config.stages, 1, deleted)
  end

  defp minute(now), do: Integer.floor_div(now, @minute)

  defp oldest(now), do: minute(now) - @minutes + 1

  ## Writing

  @doc false
  # The `:telemetry` handler callback. Runs in the process that emitted the event.
  def handle_event([:broadway | event], measurements, metadata, config) do
    case measure(event, measurements, metadata) do
      {stage, counts, time} -> record(stage, counts, time, config)
      :unknown -> :ok
    end
  catch
    # The table is gone, so the buffer was killed. Raising would do the same, but
    # log an error.
    :error, :badarg -> :telemetry.detach(config.id)
  end

  # `{stage, {messages, failed, worked}, time}`, with a time for one message or one batch.
  # A message that raised is among a processor's `failed_messages` too, so it isn't counted
  # when it raises.
  defp measure([:processor, :stop], %{duration: worked}, %{
         topology_name: pipeline,
         processor_key: key,
         successful_messages_to_ack: acked,
         successful_messages_to_forward: forwarded,
         failed_messages: failed
       })
       when is_integer(worked) and is_list(acked) and is_list(forwarded) and is_list(failed) do
    failed = length(failed)
    messages = length(acked) + length(forwarded) + failed
    {{pipeline, :processors, key}, {messages, failed, worked}, nil}
  end

  defp measure([:processor, :message, _outcome], %{duration: time}, %{
         topology_name: pipeline,
         processor_key: key
       })
       when is_integer(time),
       do: {{pipeline, :processors, key}, nil, time}

  # Only the start has the messages.
  defp measure([:batcher, :start], _measurements, %{
         topology_name: pipeline,
         batcher_key: key,
         messages: messages
       })
       when is_list(messages),
       do: {{pipeline, :batcher, key}, {length(messages), 0, 0}, nil}

  defp measure([:batcher, :stop], %{duration: worked}, %{
         topology_name: pipeline,
         batcher_key: key
       })
       when is_integer(worked),
       do: {{pipeline, :batcher, key}, {0, 0, worked}, nil}

  defp measure([:batch_processor, :stop], %{duration: worked}, %{
         topology_name: pipeline,
         batch_info: %{batcher: key},
         successful_messages: successful,
         failed_messages: failed
       })
       when is_integer(worked) and is_list(successful) and is_list(failed) do
    failed = length(failed)
    {{pipeline, :batch_processors, key}, {length(successful) + failed, failed, worked}, worked}
  end

  defp measure(_event, _measurements, _metadata), do: :unknown

  defp record(stage, counts, time, config) do
    minute = minute(config.clock.())

    if room?(stage, minute, config) do
      count(config.table, stage, minute, counts)
      time(config, stage, minute, time)
    else
      key = {:missed, :max_stages, minute}
      :ets.update_counter(config.table, key, 1, {key, 0})
    end

    :ok
  end

  defp count(_table, _stage, _minute, nil), do: :ok

  defp count(table, stage, minute, {messages, failed, worked}) do
    key = {:counts, stage, minute}
    :ets.update_counter(table, key, [{2, messages}, {3, failed}, {4, worked}], {key, 0, 0, 0})
  end

  defp time(_config, _stage, _minute, nil), do: :ok

  defp time(%{table: table, max_samples: samples}, stage, minute, time),
    do: table |> bucket({:times, stage, minute}, samples) |> Bucket.add(time, samples)

  defp bucket(table, key, samples) do
    case :ets.lookup(table, key) do
      [{_key, bucket}] ->
        bucket

      [] ->
        bucket = Bucket.new(samples, System.system_time(:microsecond))
        if :ets.insert_new(table, {key, bucket}), do: bucket, else: bucket(table, key, samples)
    end
  end

  defp room?(stage, minute, %{table: table} = config) do
    key = {:stage, stage}

    case :ets.lookup(table, key) do
      [{_key, ^minute}] ->
        true

      [{_key, _earlier}] ->
        :ets.update_element(table, key, {2, minute}) or add(key, minute, config)

      [] ->
        add(key, minute, config)
    end
  end

  # Takes a place first, so that processes adding stages at once can't pass the limit.
  defp add(key, minute, %{table: table, stages: stages, max_stages: max}) do
    cond do
      :atomics.add_get(stages, 1, 1) > max ->
        :atomics.sub(stages, 1, 1)
        false

      :ets.insert_new(table, {key, minute}) ->
        true

      # Another process added the same stage first.
      true ->
        :atomics.sub(stages, 1, 1)
        true
    end
  end

  ## Reading

  defp stages(table, oldest) do
    counts =
      table
      |> :ets.select([
        {{{:counts, :"$1", :"$2"}, :"$3", :"$4", :"$5"}, [{:>=, :"$2", oldest}],
         [{{:"$1", {{:"$3", :"$4", :"$5"}}}}]}
      ])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    times =
      table
      |> :ets.select([
        {{{:times, :"$1", :"$2"}, :"$3"}, [{:>=, :"$2", oldest}], [{{:"$1", :"$3"}}]}
      ])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    # A stage's first message can still be in a processor, which has a time for it and no count.
    Map.new(Map.keys(Map.merge(counts, times)), fn stage ->
      {stage, figures(Map.get(counts, stage, []), Map.get(times, stage, []))}
    end)
  end

  defp figures(counts, times) do
    buckets = for bucket <- times, read = Bucket.read(bucket), do: read
    [p50, p95] = Bucket.percentiles(buckets, [50, 95])

    %{
      messages: Enum.sum_by(counts, &elem(&1, 0)),
      failed: Enum.sum_by(counts, &elem(&1, 1)),
      worked_us: counts |> Enum.sum_by(&elem(&1, 2)) |> microseconds(),
      p50_us: microseconds(p50),
      p95_us: microseconds(p95)
    }
  end

  defp microseconds(nil), do: nil

  defp microseconds(native),
    do: native |> round() |> System.convert_time_unit(:native, :microsecond)

  defp missed(table, oldest) do
    table
    |> :ets.select([{{{:missed, :max_stages, :"$1"}, :"$2"}, [{:>=, :"$1", oldest}], [:"$2"]}])
    |> Enum.sum()
  end
end
