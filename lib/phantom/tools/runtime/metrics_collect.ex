defmodule Phantom.Tools.Runtime.MetricsCollect do
  @moduledoc false

  # Collects `runtime_metrics` on each observed node, called over `:erpc` in a
  # process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # The application's `Telemetry.Metrics` definitions hold functions, so each
  # node calls the metrics function itself instead of being sent the list.
  # Telemetry.Metrics is the application's dependency, not Phantom's: its
  # structs are matched by name.
  #
  # The figures come from the node's `Phantom.Tools.Runtime.MetricsBuffer`, if it
  # runs one for the same metrics. Otherwise it listens for a window. A buffer of
  # other metrics isn't read: they can have tags that the caller left out of its
  # own list on purpose. The buffer's are those from when it started, so a code
  # reload can change the caller's.
  #
  # The metrics and their history come first, sharing half the node's timeout,
  # so no handler is attached while the application's own functions run here.
  # The functions within a metric (`keep`, `measurement`, `tags`, `tag_values`) run
  # later, in the process that emitted the event.

  alias Phantom.Tools.Runtime.MetricsBuffer
  alias Phantom.Tools.Runtime.TelemetryWindow

  @types %{
    Telemetry.Metrics.Counter => "counter",
    Telemetry.Metrics.Sum => "sum",
    Telemetry.Metrics.LastValue => "last_value",
    Telemetry.Metrics.Summary => "summary",
    Telemetry.Metrics.Distribution => "distribution"
  }

  # Longer tag values are shown as "*", as `runtime_telemetry` does.
  @max_tag 255

  # Metrics that one note names at most.
  @max_named 20

  # A float holds every whole number up to this one.
  @max_whole 2 ** 53

  def metrics(%{metrics: nil}) do
    note =
      "No metrics are configured. Mount the tool with the application's Telemetry.Metrics " <>
        "list, such as mount_runtime_tools metrics: MyAppWeb.Telemetry."

    %{rows: [], total: 0, notes: [note]}
  end

  def metrics(opts) do
    Process.flag(:priority, :low)
    deadline = now() + div(opts.timeout, 2)
    {module, function} = opts.metrics

    case call({module, function, []}, deadline, &named(&1, opts.name)) do
      {:ok, []} ->
        %{rows: [], total: 0, notes: [no_metrics(opts.name)]}

      {:ok, metrics} ->
        measure(metrics, history(metrics, deadline, opts), opts)

      {:error, reason} ->
        error = "#{inspect(module)}.#{function}/0 #{reason}"
        %{rows: [], total: 0, notes: [], errors: [error]}
    end
  end

  # With its place in the list, since two metrics can share a name.
  defp named(metrics, name) do
    if is_list(metrics) and Enum.all?(metrics, &metric?/1) do
      {:ok, metrics |> Enum.filter(&named?(metric_name(&1), name)) |> Enum.with_index()}
    else
      {:error, "returned something else than a list of Telemetry.Metrics"}
    end
  end

  defp named?(_metric_name, nil), do: true
  defp named?(metric_name, name), do: String.contains?(metric_name, name)

  defp metric?(%{__struct__: type}), do: is_map_key(@types, type)
  defp metric?(_other), do: false

  defp metric_name(metric), do: Enum.join(metric.name, ".")

  defp no_metrics(nil), do: "The metrics list is empty on #{node()}."
  defp no_metrics(name), do: "No metric's name contains #{name} on #{node()}."

  # Returns what `read` makes of the result of one of the application's
  # functions, unless the deadline passes first. An error names only its kind:
  # a message can hold any value.
  defp call({module, function, args}, deadline, read) do
    task =
      Task.async(fn ->
        Process.flag(:priority, :low)

        try do
          read.(apply(module, function, args))
        catch
          :error, error ->
            %exception{} = Exception.normalize(:error, error, __STACKTRACE__)
            {:error, "raised #{inspect(exception)}"}

          :exit, _reason ->
            {:error, "exited"}

          :throw, _value ->
            {:error, "threw a value"}
        end
      end)

    case Task.yield(task, max(deadline - now(), 0)) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _timeout -> {:error, "timed out"}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp measure(metrics, history, opts) do
    with {:ok, kept} <- MetricsBuffer.read(opts.metrics_buffer),
         {:ok, ^metrics} <- named(kept.list, opts.name) do
      kept |> buffered(metrics, opts) |> summarize(history, opts)
    else
      :error ->
        listen(metrics, history, opts)

      {:ok, _other_metrics} ->
        note =
          "The MetricsBuffer on #{node()} keeps other metrics than the ones asked for, so it " <>
            "wasn't read. If your metrics changed after it started, restart it."

        metrics |> listen(history, opts) |> Map.update!(:notes, &[note | &1])
    end
  end

  ## The buffer

  defp buffered(kept, metrics, opts) do
    rows = for row <- kept.rows, named?(row.name, opts.name), do: buffer_row(row)
    missed = Enum.filter(kept.missed, &named?(&1.name, opts.name))
    counted = MapSet.new(rows ++ missed, & &1.name)

    quiet =
      for {metric, _} <- metrics, metric_name(metric) not in counted, do: metric_name(metric)

    no_room = missed(missed, :max_tag_sets)

    %{
      rows: rows,
      quiet: list_note("No events to measure on #{node()} in the last 10 minutes for", quiet),
      failed: missed(missed, :failed),
      cut:
        list_note(
          "The :max_tag_sets of the MetricsBuffer on #{node()} left no room for this many events of",
          no_room
        ),
      truncated: no_room != []
    }
  end

  defp missed(missed, reason),
    do: for(%{reason: ^reason, name: name, count: count} <- missed, do: "#{name} (#{count})")

  defp buffer_row(row) do
    row
    |> Map.new(fn {key, value} -> {key, if(key == :avg, do: value, else: whole(value))} end)
    |> Map.merge(%{node: node(), source: "buffer", first_at: timestamp(row.first_at)})
  end

  # The buffer keeps floats. A window's whole numbers are integers.
  defp whole(value) when is_float(value) and abs(value) <= @max_whole and trunc(value) == value,
    do: trunc(value)

  defp whole(value), do: value

  ## The window

  defp listen(metrics, history, opts) do
    samplers =
      for {event, metrics} <- Enum.group_by(metrics, fn {metric, _index} -> metric.event_name end),
          do: {event, &sample(&1, &2, &3, metrics)}

    case TelemetryWindow.listen(samplers, opts.window_ms, opts.max_events, __MODULE__) do
      {:ok, samples, stopped_after} ->
        metrics |> window(samples, stopped_after, opts) |> summarize(history, opts)

      :busy ->
        note = "runtime_metrics is already listening on #{node()}. Try again when it ends."
        %{rows: [], total: 0, notes: [note]}
    end
  end

  @doc false
  # What `metrics`, a list of `{metric, key}`, read from an event, as
  # `{key, {tags, value}}` or `{key, :failed}`. Also the sampler of
  # `Phantom.Tools.Runtime.MetricsBuffer`.
  def sample(_event, measurements, metadata, metrics) do
    for {metric, key} <- metrics,
        reading <- read(metric, measurements, metadata),
        do: {key, reading}
  end

  # `:telemetry` detaches a handler that raises, and with it every metric of
  # the event, so a metric that fails is only counted.
  defp read(metric, measurements, metadata) do
    value =
      if keep?(metric.keep, metadata, measurements), do: value(metric, measurements, metadata)

    cond do
      value == nil -> []
      is_number(value) -> [{tags(metric, metadata), value}]
      true -> [:failed]
    end
  catch
    _kind, _reason -> [:failed]
  end

  defp keep?(nil, _metadata, _measurements), do: true
  defp keep?(keep, metadata, _measurements) when is_function(keep, 1), do: keep.(metadata)
  defp keep?(keep, metadata, measurements), do: keep.(metadata, measurements)

  # A counter counts events, whatever they measured.
  defp value(%{__struct__: Telemetry.Metrics.Counter}, _measurements, _metadata), do: 1

  defp value(%{measurement: measurement}, measurements, metadata)
       when is_function(measurement, 2),
       do: measurement.(measurements, metadata)

  defp value(%{measurement: measurement}, measurements, _metadata)
       when is_function(measurement, 1),
       do: measurement.(measurements)

  defp value(%{measurement: key}, measurements, _metadata), do: Map.get(measurements, key)

  defp tags(%{tags: []}, _metadata), do: %{}

  # Its result is the tags, in place of a list and `tag_values`.
  defp tags(%{tags: tags}, metadata) when is_function(tags, 1),
    do: Map.new(tags.(metadata), fn {tag, value} -> {tag_name(tag), shown(value)} end)

  defp tags(%{tags: tags, tag_values: tag_values}, metadata) do
    values = tag_values.(metadata)
    for tag <- tags, %{^tag => value} <- [values], into: %{}, do: {tag_name(tag), shown(value)}
  end

  defp tag_name(tag) when is_atom(tag) or is_binary(tag), do: to_string(tag)
  defp tag_name(tag), do: inspect(tag)

  # A copy, so that a short value doesn't keep the large binary it was cut from.
  defp shown(value) when is_binary(value) and byte_size(value) <= @max_tag,
    do: :binary.copy(value)

  defp shown(value) when is_atom(value) or is_number(value), do: value

  # Such as a date or a decimal.
  defp shown(%_{} = value),
    do: if(String.Chars.impl_for(value), do: shown(to_string(value)), else: "*")

  defp shown(_value), do: "*"

  ## History

  # LiveDashboard's callback: called with each metric, then its own arguments,
  # it returns the measurements it kept, with their time in microseconds.
  defp history(_metrics, _deadline, %{metrics_history: nil}), do: []

  defp history(metrics, deadline, %{metrics_history: {module, function, args}} = opts) do
    for {metric, _index} <- metrics do
      callback = {module, function, [metric | args]}
      {metric_name(metric), call(callback, deadline, &past(&1, metric, opts.max_events))}
    end
  end

  # Summarized in the callback's own process, so its list is never copied.
  defp past(entries, metric, max) when is_list(entries) do
    entries =
      for %{label: label, measurement: value, time: time}
          when is_number(value) and is_integer(time) <- entries,
          do: {time, label(label), value}

    latest = entries |> List.keysort(0, :desc) |> Enum.take(max) |> Enum.reverse()

    rows =
      latest
      |> Enum.group_by(&elem(&1, 1))
      |> Enum.map(fn {label, [{first_at, _, _} | _] = group} ->
        {last_at, _, _} = List.last(group)

        metric
        |> row("history", Enum.map(group, &elem(&1, 2)))
        |> Map.merge(%{label: label, first_at: timestamp(first_at), last_at: timestamp(last_at)})
      end)
      |> rank()

    {:ok, {rows, length(entries) > max}}
  end

  defp past(_other, _metric, _max), do: {:error, "returned no list"}

  defp label(label) when is_nil(label) or is_binary(label), do: shown(label)
  defp label(_label), do: "*"

  defp timestamp(microseconds),
    do: microseconds |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

  ## Rows

  defp window(metrics, samples, stopped_after, opts) do
    readings = Enum.group_by(samples, &elem(&1, 0), &elem(&1, 1))

    quiet =
      for {metric, index} <- metrics, not is_map_key(readings, index), do: metric_name(metric)

    %{
      rows: Enum.flat_map(metrics, &window_rows(&1, readings)),
      quiet: list_note("No events to measure on #{node()} for", quiet),
      failed:
        for {metric, index} <- metrics,
            failed = Enum.count(Map.get(readings, index, []), &(&1 == :failed)),
            failed > 0 do
          "#{metric_name(metric)} (#{failed})"
        end,
      cut:
        stopped_after &&
          "Stopped after #{opts.max_events} measurements, #{stopped_after} ms into the window, " <>
            "on #{node()}. Pass name to listen to fewer metrics.",
      truncated: is_integer(stopped_after)
    }
  end

  # `read` is what the buffer or the window has: its rows, the metrics that failed
  # with how often, and notes on those without events and on what was left out.
  defp summarize(read, history, opts) do
    past = for {_name, {:ok, {rows, _cut?}}} <- history, row <- rows, do: row
    cut? = Enum.any?(history, &match?({_name, {:ok, {_rows, true}}}, &1))
    rows = read.rows ++ past

    notes = [
      read.cut,
      cut? &&
        "Read the latest #{opts.max_events} measurements of each metric's history on #{node()}.",
      read.quiet,
      list_note(
        "The metric's own keep, measurement, tags or tag_values failed on #{node()}, or gave no " <>
          "number, for this many events of",
        read.failed
      ),
      list_note(
        "metrics_history failed on #{node()} for",
        for({name, {:error, reason}} <- history, do: "#{name} (#{reason})")
      )
    ]

    %{
      rows: rows |> Enum.sort_by(& &1.rank) |> Enum.take(opts.limit),
      total: length(rows),
      notes: Enum.filter(notes, &is_binary/1),
      truncated: read.truncated or cut?
    }
  end

  defp list_note(_start, []), do: nil

  defp list_note(start, names) do
    names = Enum.uniq(names)
    {named, more} = Enum.split(names, @max_named)
    more = if more != [], do: " and #{length(more)} more"
    "#{start}: #{Enum.join(named, ", ")}#{more}."
  end

  defp window_rows({metric, index}, readings) do
    readings
    |> Map.get(index, [])
    |> Enum.reject(&(&1 == :failed))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {tags, values} -> metric |> row("window", values) |> Map.put(:tags, tags) end)
    |> rank()
  end

  @doc false
  # A metric's rows, busiest first. Rows are returned in the order of their
  # rank, so one metric with many tags doesn't crowd out the others.
  def rank(rows) do
    rows
    |> Enum.sort_by(& &1.count, :desc)
    |> Enum.with_index(fn row, rank -> Map.put(row, :rank, rank) end)
  end

  defp row(metric, source, values) do
    described = describe(metric)

    described
    |> Map.merge(%{node: node(), source: source, count: length(values)})
    |> Map.merge(stats(described.type, values))
  end

  @doc false
  def describe(%type{} = metric),
    do: %{name: metric_name(metric), type: Map.fetch!(@types, type), unit: metric.unit}

  # The values come in the order they were measured.
  defp stats("counter", _values), do: %{}
  defp stats("sum", values), do: %{sum: Enum.sum(values)}
  defp stats("last_value", values), do: %{last: List.last(values)}

  defp stats(_summary_or_distribution, values) do
    sorted = Enum.sort(values)
    count = length(sorted)

    %{
      min: hd(sorted),
      avg: Enum.sum(sorted) / count,
      p50: percentile(sorted, count, 50),
      p95: percentile(sorted, count, 95),
      max: List.last(sorted)
    }
  end

  # Nearest rank.
  defp percentile(sorted, count, p), do: Enum.at(sorted, ceil(count * p / 100) - 1)
end
