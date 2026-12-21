defmodule Phantom.Tools.Runtime.TelemetryCollect do
  @moduledoc false

  # Collects `runtime_telemetry` on each observed node, called over `:erpc` in
  # a process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # The libraries whose events it listens to are optional. Listening for an
  # event that nothing emits costs nothing, so only Ecto, whose event names
  # depend on the running repos, is looked up.

  @compile {:no_warn_undefined, [Ecto.Adapter, Ecto.Repo]}

  alias Phantom.Tools.Runtime.PhoenixCollect
  alias Phantom.Tools.Runtime.TelemetryWindow

  @sections ~w[requests live_view channels ecto oban http]

  def telemetry(opts) do
    Process.flag(:priority, :low)
    sections = if opts.show, do: [opts.show], else: @sections

    case Enum.flat_map(sections, &events/1) do
      [] -> %{rows: [], total: 0, notes: ["No Ecto SQL repo is running on #{node()}."]}
      events -> listen(events, opts)
    end
  end

  defp events("requests"), do: outcomes([:phoenix, :router_dispatch])

  defp events("live_view") do
    Enum.flat_map(
      [
        [:phoenix, :live_view, :mount],
        [:phoenix, :live_view, :handle_params],
        [:phoenix, :live_view, :handle_event],
        [:phoenix, :live_view, :render],
        [:phoenix, :live_component, :update],
        [:phoenix, :live_component, :handle_event]
      ],
      &outcomes/1
    )
  end

  defp events("channels"), do: [[:phoenix, :channel_joined], [:phoenix, :channel_handled_in]]
  defp events("ecto"), do: Enum.uniq(repo_events())
  defp events("oban"), do: outcomes([:oban, :job])
  defp events("http"), do: outcomes([:finch, :request]) ++ outcomes([:tesla, :request])

  defp outcomes(prefix), do: [prefix ++ [:stop], prefix ++ [:exception]]

  # Ecto SQL keeps the event a repo emits in its adapter's meta. The repo's
  # config/0 has the prefix too, but runs the application's init/2.
  defp repo_events do
    if Code.ensure_loaded?(Ecto.Repo) do
      for repo <- Ecto.Repo.all_running(),
          %{telemetry: {_repo, _log, [_ | _] = event}} <- [Ecto.Adapter.lookup_meta(repo)],
          do: event
    else
      []
    end
  rescue
    # Ecto isn't started, or a repo stopped while we looked.
    _error in [ArgumentError, RuntimeError] -> []
  end

  defp listen(events, opts) do
    case TelemetryWindow.start_link(events, opts.max_events) do
      {:ok, window} ->
        started = System.monotonic_time(:millisecond)
        full? = wait(window, opts.window_ms)
        elapsed = System.monotonic_time(:millisecond) - started
        window |> TelemetryWindow.finish() |> summarize(full? && elapsed, opts)

      {:error, {:already_started, _pid}} ->
        note = "runtime_telemetry is already listening on #{node()}. Try again when it ends."
        %{rows: [], total: 0, notes: [note]}
    end
  end

  defp wait(window, window_ms) do
    receive do
      {^window, :full} -> true
    after
      window_ms -> false
    end
  end

  ## Rows

  defp summarize(samples, stopped_after, opts) do
    {groups, folded?} = group(samples, opts.max_names)

    rows =
      groups
      |> Enum.map(&row/1)
      |> Enum.sort_by(&{&1.p95_us, &1.max_us}, :desc)

    notes = [
      stopped_after &&
        "Stopped after #{opts.max_events} events, #{stopped_after} ms into the window, " <>
          "on #{node()}. Show one section to listen for less.",
      folded? &&
        "More than #{opts.max_names} names on #{node()}: the others are counted together " <>
          "as (other) in their section."
    ]

    %{
      rows: Enum.take(rows, opts.limit),
      total: length(rows),
      notes: Enum.filter(notes, &is_binary/1),
      truncated: is_integer(stopped_after) or folded?
    }
  end

  defp group(samples, max_names) do
    Enum.reduce(samples, {%{}, false}, fn {_number, section, name, duration, queue, failed?},
                                          {groups, folded?} ->
      key = {section, format(section, name)}
      fold? = not is_map_key(groups, key) and map_size(groups) >= max_names
      key = if fold?, do: {section, "(other)"}, else: key
      sample = {duration, queue, failed?}
      {Map.update(groups, key, [sample], &[sample | &1]), folded? or fold?}
    end)
  end

  defp format("live_view", {module, callback, nil}), do: "#{inspect(module)} #{callback}"

  defp format("live_view", {module, callback, event}),
    do: "#{inspect(module)} #{callback} #{mask(event)}"

  # In parentheses, which mask/1 never leaves in, so no message shares its name.
  defp format("channels", {channel, :join}), do: "#{inspect(channel)} (join)"
  defp format("channels", {channel, event}), do: "#{inspect(channel)} #{mask(event)}"
  defp format("ecto", {repo, nil}), do: "#{inspect(repo)} (no table)"
  defp format("ecto", {repo, table}), do: "#{inspect(repo)} #{table}"
  defp format("oban", {worker, queue}), do: "#{worker} (#{queue})"
  defp format(_section, {verb, route_or_host}), do: "#{verb} #{route_or_host}"

  # The client names the event, so it can hold anything.
  defp mask(event), do: PhoenixCollect.mask_topic(event)

  defp row({{section, name}, samples}) do
    durations = samples |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    Map.merge(
      %{
        section: section,
        node: node(),
        name: name,
        count: length(samples),
        errors: Enum.count(samples, &elem(&1, 2)),
        p50_us: percentile(durations, 50),
        p95_us: percentile(durations, 95),
        max_us: percentile(durations, 100)
      },
      queue(section, samples)
    )
  end

  # Ecto's wait for a pool connection, or a job's in its queue. A query in a
  # transaction already has its connection, and has no such time.
  defp queue(section, samples) when section in ["ecto", "oban"] do
    times = samples |> Enum.map(&elem(&1, 1)) |> Enum.filter(&is_integer/1) |> Enum.sort()

    %{
      queue_p50_us: percentile(times, 50),
      queue_p95_us: percentile(times, 95),
      queue_max_us: percentile(times, 100)
    }
  end

  defp queue(_section, _samples), do: %{}

  # Nearest rank, in microseconds.
  defp percentile([], _p), do: nil

  defp percentile(sorted, p) do
    sorted
    |> Enum.at(ceil(length(sorted) * p / 100) - 1)
    |> System.convert_time_unit(:native, :microsecond)
  end
end
