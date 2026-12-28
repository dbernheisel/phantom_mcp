defmodule Phantom.Tools.Runtime.BroadwayCollect do
  @moduledoc false

  # Collects `runtime_broadway` on each observed node, called over `:erpc` in a
  # process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # `Broadway.topology/1` has a pipeline's stages, but not their options, and their
  # processes only by a prefix, which is no name at all when the pipeline's isn't an
  # atom. Its supervision tree has the processes, and the specs they were started from
  # have the options. Those specs also hold the pipeline's context and the producer's own
  # options, such as credentials: they stay in the process that reads the pipeline, which
  # picks what it returns by name.
  #
  # The figures come from the node's `Phantom.Tools.Runtime.BroadwayBuffer`.

  alias Phantom.Tools.Runtime.BroadwayBuffer

  @compile {:no_warn_undefined, Broadway}

  @producer Broadway.Topology.ProducerStage
  @processor Broadway.Topology.ProcessorStage
  @batcher Broadway.Topology.BatcherStage
  @batch_processor Broadway.Topology.BatchProcessorStage

  # Pipelines read at once.
  @at_once 50

  # Under a minute of listening counts as one, so that a few messages after a start
  # don't show as many a minute.
  @minute_ms to_timeout(minute: 1)

  @no_figures %{
    messages: nil,
    failed: nil,
    messages_per_min: nil,
    failed_per_min: nil,
    p50_us: nil,
    p95_us: nil,
    busy: nil
  }

  def pipelines(opts) do
    Process.flag(:priority, :low)

    case running() do
      {:ok, names} ->
        names |> Enum.filter(&named?(&1, opts.pipeline)) |> read(opts)

      {:error, note} ->
        nothing(note)
    end
  end

  defp nothing(note), do: %{rows: [], total: 0, notes: [note]}

  defp running do
    cond do
      not Code.ensure_loaded?(Broadway) ->
        {:error, "Broadway isn't loaded on #{node()}."}

      not List.keymember?(Application.started_applications(), :broadway, 0) ->
        {:error, "Broadway isn't started on #{node()}."}

      true ->
        # Broadway keeps the name of a pipeline that stopped, which one on another node can
        # have now, such as with `:global`.
        {:ok, Enum.filter(Broadway.all_running(), &here?(GenServer.whereis(&1)))}
    end
  end

  defp here?(pid), do: is_pid(pid) and node(pid) == node()

  defp named?(_name, nil), do: true
  defp named?(name, filter), do: name |> inspect() |> String.contains?(filter)

  defp read([], %{pipeline: nil}), do: nothing("No Broadway pipeline runs on #{node()}.")

  defp read([], %{pipeline: filter}),
    do: nothing("No pipeline's name contains #{filter} on #{node()}.")

  defp read(names, opts) do
    {figures, notes} = figures(opts.buffer)

    rows =
      names
      |> Task.async_stream(&read_pipeline/1,
        max_concurrency: @at_once,
        timeout: max(div(opts.timeout, 4), 1),
        on_timeout: :kill_task
      )
      |> Enum.zip_with(names, fn
        {:ok, stages}, name -> {name, stages, nil}
        {:exit, :timeout}, name -> {name, topology(name), "didn't answer"}
      end)
      # One that stopped since they were listed has no stages.
      |> Enum.reject(fn {_name, stages, _error} -> stages == [] end)
      |> Enum.map(&row(&1, figures))
      |> rank()

    %{rows: Enum.take(rows, opts.limit), total: length(rows), notes: notes}
  end

  @doc false
  # Those that fail most first, then those with the most messages waiting.
  def rank(rows) do
    Enum.sort_by(rows, &{-(&1.failed_per_min || 0), -(&1.message_queue_len || 0), &1.pipeline})
  end

  ## Stages

  # In the order messages go through them.
  defp topology(name) do
    topology = Broadway.topology(name)

    producers =
      for stage <- topology[:producers], do: stage(:producers, nil, stage.name, stage.concurrency)

    processors =
      for stage <- topology[:processors],
          do: stage(:processors, stage.processor_key, stage.name, stage.concurrency)

    batchers =
      for stage <- topology[:batchers],
          batcher <- [
            stage(:batcher, stage.batcher_key, stage.batcher_name, 1),
            stage(:batch_processors, stage.batcher_key, stage.name, stage.concurrency)
          ],
          do: batcher

    producers ++ processors ++ batchers
  catch
    # It stopped.
    :exit, _reason -> []
  end

  defp stage(kind, key, name, concurrency) do
    %{
      stage: kind,
      key: key,
      name: name,
      concurrency: concurrency,
      process_count: nil,
      message_queue_len: nil,
      options: %{}
    }
  end

  defp read_pipeline(name) do
    Process.flag(:priority, :low)
    stages = topology(name)
    batchers = for %{stage: :batcher} = stage <- stages, into: %{}, do: {stage.name, stage.key}
    found = Map.new(workers(name), &found(&1, batchers))

    for stage <- stages do
      case Map.fetch(found, {stage.stage, stage.key}) do
        {:ok, {pids, args}} -> Map.merge(stage, processes(pids, options(stage.stage, args, name)))
        :error -> stage
      end
    end
  catch
    :exit, _reason -> []
  end

  defp processes(pids, options) do
    lengths = for pid <- pids, {_, length} <- [Process.info(pid, :message_queue_len)], do: length
    %{process_count: length(lengths), message_queue_len: Enum.sum(lengths), options: options}
  end

  ## Processes

  # `{module, pids, args}` of each stage. Its processes have a supervisor of their own,
  # and were all started from the same arguments, but for their index.
  defp workers(name) do
    pipeline = GenServer.whereis(name)

    for supervisor <- links(pipeline),
        Process.info(supervisor, :parent) == {:parent, pipeline},
        worker <- workers_below(supervisor),
        do: worker
  end

  defp links(pipeline) do
    with true <- here?(pipeline),
         {:links, links} <- Process.info(pipeline, :links) do
      Enum.filter(links, &is_pid/1)
    else
      # It stopped or moved since they were listed.
      _gone -> exit(:noproc)
    end
  end

  defp workers_below(supervisor) do
    supervisor
    |> Supervisor.which_children()
    |> Enum.group_by(fn {_id, _pid, _type, modules} -> modules end)
    |> Enum.flat_map(fn
      {[Supervisor], children} ->
        for {_id, pid, _type, _modules} when is_pid(pid) <- children,
            worker <- workers_below(pid),
            do: worker

      {[module], [{id, _pid, _type, _modules} | _] = children}
      when module in [@producer, @processor, @batcher, @batch_processor] ->
        pids = for {_id, pid, _type, _modules} when is_pid(pid) <- children, do: pid
        [{module, pids, args(supervisor, id)}]

      # A process of the producer's own.
      _another ->
        []
    end)
  end

  defp args(supervisor, id) do
    with {:ok, %{start: {_module, :start_link, [args | _]}}} <-
           :supervisor.get_childspec(supervisor, id),
         true <- Keyword.keyword?(args) do
      args
    else
      _unknown -> []
    end
  end

  defp found({@producer, pids, args}, _batchers), do: {{:producers, nil}, {pids, args}}

  defp found({@processor, pids, args}, _batchers),
    do: {{:processors, args[:processor_key]}, {pids, args}}

  defp found({@batcher, pids, args}, _batchers), do: {{:batcher, args[:batcher]}, {pids, args}}

  # Its `:batcher` is the name of the process before it.
  defp found({@batch_processor, pids, args}, batchers),
    do: {{:batch_processors, batchers[args[:batcher]]}, {pids, args}}

  ## Options

  defp options(:producers, args, name) do
    module =
      case args[:module] do
        {module, _options} when is_atom(module) -> module
        _unknown -> nil
      end

    # It can change while the pipeline runs.
    case args[:rate_limiting] && Broadway.get_rate_limiting(name) do
      {:ok, limit} ->
        set(module: module, allowed_messages: limit.allowed_messages, interval_ms: limit.interval)

      _not_limited ->
        set(module: module)
    end
  end

  defp options(:processors, args, _name) do
    config = if Keyword.keyword?(args[:processor_config]), do: args[:processor_config], else: []

    set(
      max_demand: number(config[:max_demand]),
      min_demand: number(config[:min_demand]),
      partitioned: partitioned(config)
    )
  end

  defp options(:batcher, args, _name) do
    set(
      batch_size:
        if(is_tuple(args[:batch_size]), do: "function", else: number(args[:batch_size])),
      batch_timeout_ms: number(args[:batch_timeout]),
      max_demand: number(args[:max_demand]),
      partitioned: partitioned(args)
    )
  end

  defp options(:batch_processors, _args, _name), do: %{}

  defp set(options), do: for({name, value} <- options, value != nil, into: %{}, do: {name, value})

  defp number(value), do: if(is_integer(value), do: value)

  defp partitioned(config), do: if(is_function(config[:partition_by]), do: true)

  ## Figures

  defp figures(buffer) do
    case BroadwayBuffer.read(buffer) do
      {:ok, %{missed: 0} = read} ->
        {read, []}

      {:ok, read} ->
        note =
          "The :max_stages of the BroadwayBuffer on #{node()} left no room for " <>
            "#{read.missed} events, so some stages have too few messages or none."

        {read, [note]}

      :error ->
        note =
          "No #{inspect(buffer)} runs on #{node()}, so nothing counts what its pipelines do. " <>
            "Add Phantom.Tools.Runtime.BroadwayBuffer to your supervision tree to see how many " <>
            "messages each stage handles and fails, how long they take and how busy it is."

        {nil, [note]}
    end
  end

  defp row({name, stages, error}, figures) do
    stages = Enum.map(stages, &Map.merge(&1, stage_figures(&1, name, figures)))
    processors = Enum.find(stages, &(&1.stage == :processors))
    failed = add_up(stages, :failed)

    %{
      node: node(),
      pipeline: inspect(name),
      process_count: add_up(stages, :process_count),
      message_queue_len: add_up(stages, :message_queue_len),
      # Each message goes through a processor first, and fails once at most.
      messages: processors.messages,
      failed: failed,
      messages_per_min: processors.messages_per_min,
      failed_per_min: failed && per_minute(failed, figures),
      stages: Enum.map(stages, &Map.delete(&1, :name)),
      error: error
    }
  end

  # nil when none of the stages has any.
  defp add_up(stages, figure) do
    case for %{^figure => number} when number != nil <- stages, do: number do
      [] -> nil
      numbers -> Enum.sum(numbers)
    end
  end

  defp stage_figures(_stage, _name, nil), do: @no_figures

  # Broadway emits no events for producers.
  defp stage_figures(%{stage: :producers}, _name, _figures), do: @no_figures

  defp stage_figures(%{stage: kind, key: key} = stage, name, figures) do
    counted =
      Map.get(figures.stages, {name, kind, key}, %{
        messages: 0,
        failed: 0,
        worked_us: 0,
        p50_us: nil,
        p95_us: nil
      })

    # Only processors and batch processors can fail a message.
    failed = if kind != :batcher, do: counted.failed

    %{
      messages: counted.messages,
      failed: failed,
      messages_per_min: per_minute(counted.messages, figures),
      failed_per_min: failed && per_minute(failed, figures),
      p50_us: counted.p50_us,
      p95_us: counted.p95_us,
      busy: busy(counted.worked_us, figures.listened_ms, stage)
    }
  end

  defp per_minute(count, %{listened_ms: listened}),
    do: Float.round(count * @minute_ms / max(listened, @minute_ms), 1)

  # The share of its processes' time that a stage worked. Work counts when it ends, so
  # what began before the window can make it more than all of it.
  defp busy(worked_us, listened_ms, %{concurrency: concurrency}),
    do: min(Float.round(worked_us / (max(listened_ms, 1) * 1_000 * concurrency), 4), 1.0)
end
