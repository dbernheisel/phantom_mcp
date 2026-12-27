defmodule Phantom.Tools.Runtime.MetricsBuffer do
  @moduledoc """
  Keeps the figures of your application's `Telemetry.Metrics` on this node for
  the last 10 minutes. Add it to your application's supervision tree:

      children = [
        # ...
        {Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry}
      ]

  The `runtime_metrics` tool of `Phantom.Tools.Runtime` and the dashboard's
  Metrics page read it at once, when their `:metrics` return the same list.
  Without it, they listen for some seconds each time.

  It attaches a `:telemetry` handler for each event of your metrics. The handler
  runs in the process that emitted the event, and adds each measurement to the
  current minute of its metric and tags. A minute holds how many events there
  were, when the first came, the sum, the last, the smallest and the largest
  value, and a random sample of the values for the percentiles.

  It never grows past its limits: 10 minutes, `:max_tag_sets` for each metric
  and `:max_samples` for each minute. With the defaults, a summary or a
  distribution takes up to about 1.2 MB, and any other metric up to 0.4 MB.

  It keeps a metric's own `:tags` only, after its `:tag_values`, and no other
  metadata. A tag value that is long, or isn't a plain value, is kept as `*`. The
  others are kept as they are, so they can hold sensitive values.

  Options:

  - `:metrics` - the module or `{module, function}` that returns your list of
    `Telemetry.Metrics`. A module's `metrics/0` is called. It is called once,
    when the buffer starts, so restart the buffer after you change the list.
    Required.
  - `:max_tag_sets` - combinations of tag values kept for each metric. The events
    of any more are only counted, until one has had no events for 10 minutes.
    Default `100`.
  - `:max_samples` - values kept for the percentiles of each minute. Default
    `100`.
  - `:name` - the buffer's name, for more than one. Default
    `Phantom.Tools.Runtime.MetricsBuffer`.

  ```mermaid
  stateDiagram-v2
    [*] --> Listening: init attaches the telemetry handlers
    Listening --> Listening: an event is measured (written by the handler, not this process)
    Listening --> Listening: every minute, deletes what is older than 10 minutes
    Listening --> [*]: terminate detaches the handlers
  ```
  """

  # The table's rows:
  #
  # - `{:metrics, list, metrics, clock}`: the application's list, and each
  #   metric's index and description.
  # - `{{:tag_set, index, tags}, id, minute}`: a metric's tags, and the last
  #   minute they had an event.
  # - `{{:bucket, id, minute}, bucket}`: a `Bucket` of a tag set.
  # - `{{:missed, {index, reason}, minute}, count}`: events not measured.

  use GenServer

  alias Phantom.Tools.Runtime.MetricsBuffer.Bucket
  alias Phantom.Tools.Runtime.MetricsCollect

  @minute to_timeout(minute: 1)
  @minutes 10

  @default_tag_sets 100
  @default_samples 100

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc false
  # The application's list when the buffer started, and the figures of each
  # metric and tag set over the window, in the order of the metrics and the
  # busiest tags first, with the events that weren't measured:
  # `:max_tag_sets` for no room, `:failed` for a metric whose own functions
  # failed, or gave no number or one too large. p50 and p95 are nil only when
  # `:max_samples` is 0. `:error` when no buffer of that name is running on
  # this node.
  #
  # When processes add the same tags at once and take the last place, some of
  # their first events can count as `:max_tag_sets`, though the tags are kept.
  def read(name) do
    # Without the row, the buffer is still starting.
    with true <- :ets.whereis(name) != :undefined,
         [{:metrics, list, metrics, clock}] <- :ets.lookup(name, :metrics) do
      current = minute(clock)
      minutes = (current - @minutes + 1)..current

      {:ok,
       %{
         list: list,
         rows: rows(name, metrics, minutes),
         missed: missed(name, metrics, minutes)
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
    samples = Keyword.get(opts, :max_samples, @default_samples)
    list = opts |> Keyword.fetch!(:metrics) |> list()

    metrics =
      for {metric, index} <- Enum.with_index(list, 1) do
        described = MetricsCollect.describe(metric)
        {metric, {index, if(percentiles?(described), do: samples, else: 0)}, described}
      end

    :ets.new(name, [:named_table, :public, :set, read_concurrency: true, write_concurrency: true])
    described = for {_metric, {index, _samples}, described} <- metrics, do: {index, described}
    :ets.insert(name, {:metrics, list, described, clock})

    config = %{
      # Not the name: a handler left by a killed buffer must not write to the next one's table.
      table: :ets.whereis(name),
      clock: clock,
      tag_sets: :atomics.new(max(length(metrics), 1), signed: true),
      max_tag_sets: Keyword.get(opts, :max_tag_sets, @default_tag_sets)
    }

    schedule_prune()
    {:ok, %{ids: attach(name, metrics, config), config: config}}
  end

  @impl GenServer
  def handle_info(:prune, %{config: config} = state) do
    prune(config)
    schedule_prune()
    {:noreply, state}
  end

  # Such as the exit of a process that the metrics function linked.
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state), do: Enum.each(state.ids, &:telemetry.detach/1)

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  defp list({module, function}), do: apply(module, function, [])
  defp list(module), do: module.metrics()

  # A handler for each event, so that an event copies only its own metrics.
  defp attach(name, metrics, config) do
    ref = make_ref()

    for {event, metrics} <- Enum.group_by(metrics, fn {metric, _, _} -> metric.event_name end) do
      id = {__MODULE__, name, {ref, event}}
      metrics = for {metric, key, _described} <- metrics, do: {metric, key}
      config = Map.merge(config, %{id: id, metrics: metrics})
      :ok = :telemetry.attach(id, event, &__MODULE__.handle_event/4, config)
      id
    end
  end

  defp schedule_prune, do: Process.send_after(self(), :prune, @minute)

  defp prune(%{table: table, tag_sets: tag_sets} = config) do
    oldest = minute(config.clock) - @minutes + 1
    old = [{:<, :"$1", oldest}]
    :ets.select_delete(table, [{{{:_, :_, :"$1"}, :_}, old, [true]}])
    [{:metrics, _list, metrics, _clock}] = :ets.lookup(table, :metrics)

    for {index, _described} <- metrics do
      deleted = :ets.select_delete(table, [{{{:tag_set, index, :_}, :_, :"$1"}, old, [true]}])
      :atomics.sub(tag_sets, index, deleted)
    end
  end

  defp minute(clock), do: Integer.floor_div(clock.(), @minute)

  ## Writing

  @doc false
  # The `:telemetry` handler callback. Runs in the process that emitted the event.
  def handle_event(event, measurements, metadata, config) do
    minute = minute(config.clock)

    for {{index, samples}, reading} <-
          MetricsCollect.sample(event, measurements, metadata, config.metrics),
        do: record(reading, index, samples, minute, config)

    :ok
  catch
    # The table is gone, so the buffer was killed. Raising would do the same, but
    # log an error.
    :error, :badarg -> :telemetry.detach(config.id)
  end

  defp record(:failed, index, _samples, minute, config),
    do: miss(config.table, index, :failed, minute)

  defp record({tags, value}, index, samples, minute, config) do
    with {:ok, id} <- tag_set(index, tags, minute, config),
         :ok <- config.table |> bucket(id, samples, minute) |> Bucket.add(value, samples) do
      :ok
    else
      :full -> miss(config.table, index, :max_tag_sets, minute)
      :error -> miss(config.table, index, :failed, minute)
    end
  end

  defp miss(table, index, reason, minute) do
    key = {:missed, {index, reason}, minute}
    :ets.update_counter(table, key, 1, {key, 0})
  end

  defp tag_set(index, tags, minute, %{table: table} = config) do
    key = {:tag_set, index, tags}

    case :ets.lookup(table, key) do
      [{_key, id, ^minute}] ->
        {:ok, id}

      [{_key, id, _earlier}] ->
        :ets.update_element(table, key, {3, minute})
        {:ok, id}

      [] ->
        add_tag_set(key, minute, config)
    end
  end

  # Takes a place first, so that processes adding tags at once can't pass the limit.
  defp add_tag_set({:tag_set, index, tags} = key, minute, config) do
    %{table: table, tag_sets: tag_sets, max_tag_sets: max} = config
    id = System.unique_integer()

    cond do
      :atomics.add_get(tag_sets, index, 1) > max ->
        :atomics.sub(tag_sets, index, 1)
        :full

      :ets.insert_new(table, {key, id, minute}) ->
        {:ok, id}

      true ->
        :atomics.sub(tag_sets, index, 1)
        tag_set(index, tags, minute, config)
    end
  end

  defp bucket(table, id, samples, minute) do
    key = {:bucket, id, minute}

    case :ets.lookup(table, key) do
      [{_key, bucket}] ->
        bucket

      [] ->
        bucket = Bucket.new(samples, System.system_time(:microsecond))

        if :ets.insert_new(table, {key, bucket}),
          do: bucket,
          else: bucket(table, id, samples, minute)
    end
  end

  ## Reading

  defp rows(table, metrics, minutes) do
    tag_sets =
      table
      |> :ets.select([{{{:tag_set, :"$1", :"$2"}, :"$3", :_}, [], [{{:"$1", {{:"$2", :"$3"}}}}]}])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Enum.flat_map(metrics, fn {index, described} ->
      tag_sets
      |> Map.get(index, [])
      |> Enum.flat_map(fn {tags, id} -> row(described, tags, buckets(table, id, minutes)) end)
      |> MetricsCollect.rank()
    end)
  end

  # Oldest first.
  defp buckets(table, id, minutes) do
    for minute <- minutes,
        {_key, bucket} <- :ets.lookup(table, {:bucket, id, minute}),
        read = Bucket.read(bucket),
        do: read
  end

  defp row(_described, _tags, []), do: []

  defp row(described, tags, [first | _] = buckets) do
    count = total(buckets, :count)

    [
      described
      |> Map.merge(%{tags: tags, count: count, first_at: first.first_at})
      |> Map.merge(figures(described.type, buckets, count))
    ]
  end

  defp figures("counter", _buckets, _count), do: %{}
  defp figures("sum", buckets, _count), do: %{sum: total(buckets, :sum)}
  defp figures("last_value", buckets, _count), do: %{last: List.last(buckets).last}

  defp figures(_summary_or_distribution, buckets, count) do
    samples = weighted_samples(buckets)

    %{
      min: buckets |> Enum.map(& &1.min) |> Enum.min(),
      avg: total(buckets, :sum) / count,
      p50: percentile(samples, 50),
      p95: percentile(samples, 95),
      max: buckets |> Enum.map(& &1.max) |> Enum.max()
    }
  end

  defp percentiles?(%{type: type}), do: type in ["summary", "distribution"]

  defp total(buckets, figure), do: buckets |> Enum.map(&Map.fetch!(&1, figure)) |> Enum.sum()

  # A busy minute's sample stands for more events than a quiet one's.
  defp weighted_samples(buckets) do
    samples =
      for %{samples: [_ | _] = samples, count: count} <- buckets,
          weight = count / length(samples),
          sample <- samples,
          do: {sample, weight}

    List.keysort(samples, 0)
  end

  # Nearest rank.
  defp percentile([], _p), do: nil

  defp percentile(samples, p) do
    rank = (samples |> Enum.map(&elem(&1, 1)) |> Enum.sum()) * p / 100

    Enum.reduce_while(samples, 0, fn {sample, weight}, passed ->
      if passed + weight >= rank, do: {:halt, sample}, else: {:cont, passed + weight}
    end)
  end

  defp missed(table, metrics, minutes) do
    counts =
      table
      |> :ets.select([
        {{{:missed, :"$1", :"$2"}, :"$3"}, [{:>=, :"$2", minutes.first}], [{{:"$1", :"$3"}}]}
      ])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    for {index, %{name: name}} <- metrics,
        reason <- [:failed, :max_tag_sets],
        counts = counts[{index, reason}],
        do: %{name: name, reason: reason, count: Enum.sum(counts)}
  end
end
