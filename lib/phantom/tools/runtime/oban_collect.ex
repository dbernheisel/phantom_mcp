defmodule Phantom.Tools.Runtime.ObanCollect do
  @moduledoc false

  # Collects `runtime_oban` on each observed node, called over `:erpc` in a
  # process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # Oban is optional, so its modules are called only once `with_oban/2` finds
  # an instance running, and queries are SQL rather than `Ecto.Query` macros,
  # which would need Ecto at compile time. The SQL is what Postgres, SQLite and
  # MySQL share.
  #
  # `args` and `meta` are never selected. A job's errors are, for the
  # exception each names; their text stays here.
  #
  # Producers get a quarter of the node's timeout and the database half, so a
  # stuck one costs an error or a note, not the node's answer.

  @compile {:no_warn_undefined, [Oban, Oban.Job, Oban.Met, Oban.Registry, Oban.Repo, Ecto.Type]}

  @job_columns ~w[id state queue worker attempt max_attempts priority tags errors attempted_by
                  inserted_at scheduled_at attempted_at discarded_at]a

  # Not `completed` and `cancelled`, which can be most of the table.
  @counted_states ~w[available scheduled retryable executing discarded]
  @unfinished_states ~w[available scheduled retryable executing]

  # Met counts about once a second.
  @met_lookback_s 5
  @trend_minutes 10

  # A producer's list of running jobs, as Met has it, is up to a second old.
  @settle_s 5

  @errors_shown 5
  @producers_shown 10

  ## Views

  def queues(opts) do
    with_oban(opts, fn conf ->
      producers = conf |> producers(opts) |> Enum.group_by(& &1.queue)
      counts = met_counts(conf, opts) || query_counts(conf, opts)
      now = DateTime.utc_now()

      rows =
        (Map.keys(counts.queues || %{}) ++ Map.keys(producers))
        |> Enum.uniq()
        |> Enum.filter(&(opts.queue in [nil, &1]))
        |> Enum.map(&queue_row(&1, counts, Map.get(producers, &1, []), now))
        |> Enum.sort_by(&{-(&1.available || 0), &1.queue})

      %{
        rows: Enum.take(rows, opts.limit),
        total: length(rows),
        notes: counts.notes,
        errors: counts.errors,
        truncated: counts.capped?
      }
    end)
  end

  def stuck(opts) do
    with_oban(opts, fn conf ->
      producers = producers(conf, opts)
      now = DateTime.utc_now()

      list_jobs(conf, opts, "executing", "attempted_at", fn job ->
        seconds = age(job.attempted_at, now)

        if seconds == nil or seconds >= opts.older_than_s,
          do: [
            Map.merge(job_row(job), %{
              executing_s: seconds,
              holder: holder(job, seconds, producers, conf)
            })
          ],
          else: []
      end)
    end)
  end

  def retrying(opts), do: with_oban(opts, &list_jobs(&1, opts, "retryable", "scheduled_at"))

  def discarded(opts),
    do: with_oban(opts, &list_jobs(&1, opts, "discarded", "discarded_at DESC"))

  def scheduled(opts), do: with_oban(opts, &list_jobs(&1, opts, "scheduled", "scheduled_at"))

  # Oban doesn't record a conflict, so this counts what a new unique job could
  # conflict with. Finished jobs can conflict too, within the period; counting
  # them could mean reading most of the table.
  def unique(opts) do
    with_oban(opts, fn conf ->
      columns = "worker, state, inserted_at, scheduled_at"
      aggregates = "worker, state, count(*), max(inserted_at), max(scheduled_at)"

      case query_groups(conf, aggregates, columns, "worker, state", @unfinished_states, opts) do
        {:ok, rows} -> unique_rows(conf, rows, opts)
        {:error, message} -> %{rows: [], total: 0, notes: [], errors: [message]}
      end
    end)
  end

  ## Instance

  defp with_oban(opts, collect) do
    Process.flag(:priority, :low)

    if Code.ensure_loaded?(Oban) do
      running = instances()

      if opts.oban in running,
        do: opts.oban |> Oban.config() |> collect.(),
        else: nothing("No Oban instance named #{inspect(opts.oban)} runs#{others(running)}")
    else
      nothing("Oban isn't loaded on #{node()}.")
    end
  end

  defp nothing(note), do: %{rows: [], total: 0, notes: [note]}

  defp instances do
    config? = {:==, {:map_get, :__struct__, :"$2"}, Oban.Config}

    if Process.whereis(Oban.Registry),
      do: Oban.Registry.select([{{:"$1", :_, :"$2"}, [config?], [:"$1"]}]),
      else: []
  end

  defp others([]), do: " on #{node()}."

  defp others(running) do
    names = Enum.map_join(running, ", ", &inspect/1)
    " on #{node()}, only #{names}. Mount the tool with oban: and the name."
  end

  ## Producers

  # This node's own, and with Met those of the nodes it hears from. Met keeps
  # the last check of a producer that stopped answering for half a minute.
  defp producers(conf, opts) do
    local = local_producers(conf, opts)
    uuids = for producer <- local, producer.responding, do: producer.uuid
    silent = for producer <- local, not producer.responding, do: {producer.node, producer.queue}

    others =
      Enum.reject(met_producers(conf), &(&1.uuid in uuids or {&1.node, &1.queue} in silent))

    local ++ others
  end

  # Asked one by one: Oban.check_all_queues/1 exits when one doesn't answer.
  defp local_producers(conf, opts) do
    queues = Oban.Registry.select([{{{conf.name, {:producer, :"$1"}}, :_, :_}, [], [:"$1"]}])

    queues
    |> Task.async_stream(&Oban.check_queue(conf.name, queue: &1),
      max_concurrency: max(length(queues), 1),
      timeout: max(div(opts.timeout, 4), 1),
      on_timeout: :kill_task
    )
    |> Enum.zip_with(queues, fn
      {:ok, %{} = check}, _queue ->
        producer(Map.new(check, fn {key, value} -> {to_string(key), value} end))

      _no_answer, queue ->
        %{producer(%{"queue" => queue, "node" => conf.node}) | responding: false}
    end)
  end

  defp met_producers(conf) do
    name = if is_binary(conf.name), do: conf.name, else: inspect(conf.name)

    with_met(conf, [], fn ->
      for %{"name" => ^name} = check <- Oban.Met.checks(conf.name), do: producer(check)
    end)
  end

  # Met's checks name the limit `local_limit`, as Oban Pro's do.
  defp producer(check) do
    %{
      queue: check["queue"],
      uuid: check["uuid"],
      node: check["node"],
      responding: true,
      paused: check["paused"],
      limit: check["local_limit"] || check["limit"],
      running: check["running"],
      shutting_down: check["shutdown_started_at"] != nil
    }
  end

  defp producer_row(producer) do
    producer
    |> Map.take(~w[node responding paused limit shutting_down]a)
    |> Map.put(:running, producer.running && length(producer.running))
  end

  # Whether the producer that took an executing job still runs it.
  defp holder(job, seconds, producers, conf) do
    taken_by = attempted_by(job)
    theirs = Enum.filter(producers, &(&1.node == taken_by))

    cond do
      Enum.any?(producers, &(job.id in (&1.running || []))) -> "running"
      seconds == nil or seconds < @settle_s -> "unknown"
      Enum.any?(theirs, &(not &1.responding)) -> "unknown"
      theirs != [] or taken_by == conf.node -> "orphaned"
      met?(conf) -> "node_not_seen"
      true -> "unknown"
    end
  end

  # The node's name, then with some engines the producer's UUID.
  defp attempted_by(%{attempted_by: [node | _]}), do: node
  defp attempted_by(_job), do: nil

  ## Counts

  defp met?(conf),
    do: Code.ensure_loaded?(Oban.Met) and is_pid(Oban.Registry.whereis(conf.name, Oban.Met))

  # Met keeps its tables in processes of its own, so a read fails while they
  # restart.
  defp with_met(conf, default, read) do
    if met?(conf), do: read.(), else: default
  rescue
    _ in [ArgumentError, MatchError] -> default
  end

  # nil when Met isn't running or has counted nothing lately.
  defp met_counts(conf, opts) do
    with_met(conf, nil, fn ->
      if met_latest(conf, []) != %{} do
        queues =
          for state <- @counted_states,
              {queue, count} <- met_latest(conf, state: state),
              reduce: %{} do
            queues -> put_count(queues, queue, state, count)
          end

        {oldest, notes} = oldest_available(conf, queues, opts)

        %{
          queues: queues,
          oldest: oldest,
          trend: met_trend(conf),
          notes: ["Counts on #{node()} come from Oban Met." | notes],
          errors: [],
          capped?: false
        }
      end
    end)
  end

  defp met_latest(conf, filters) do
    Oban.Met.latest(conf.name, :full_count,
      group: "queue",
      filters: filters,
      lookback: @met_lookback_s
    )
  end

  # The most jobs available in each of the last minutes, oldest first. nil for
  # a minute Met recorded nothing in, such as before it started.
  defp met_trend(conf) do
    # `:since` is exclusive, and the newest count can be this second's.
    since = System.system_time(:second) + 1
    opts = [by: 60, lookback: @trend_minutes * 60, operation: :max, since: since]
    recorded = for {minute, _, _} <- Oban.Met.timeslice(conf.name, :full_count, opts), do: minute
    available = [group: "queue", filters: [state: "available"]] ++ opts

    counts =
      for {minute, count, queue} <- Oban.Met.timeslice(conf.name, :full_count, available),
          into: %{},
          do: {{queue, minute}, count}

    fn queue ->
      for minute <- (@trend_minutes - 1)..0//-1,
          do: if(minute in recorded, do: Map.get(counts, {queue, minute}, 0))
    end
  end

  # Met doesn't know how long jobs have waited.
  defp oldest_available(conf, queues, opts) do
    if Enum.any?(queues, fn {_queue, counts} -> Map.get(counts, "available", 0) > 0 end) do
      case query_states(conf, ["available"], opts) do
        {:ok, %{oldest: oldest, notes: notes}} ->
          {oldest, notes}

        {:error, message} ->
          {%{}, ["Couldn't read each queue's oldest available job. #{message}"]}
      end
    else
      {%{}, []}
    end
  end

  defp query_counts(conf, opts) do
    note =
      if met?(conf),
        do: "Counts on #{node()} come from a query of oban_jobs: Oban Met has none yet.",
        else:
          "Counts on #{node()} come from a query of oban_jobs, and producers are that node's " <>
            "only: Oban Met isn't running."

    case query_states(conf, @counted_states, opts) do
      {:ok, counts} ->
        Map.merge(counts, %{
          trend: nil,
          notes: [note | counts.notes],
          errors: [],
          capped?: counts.notes != []
        })

      {:error, message} ->
        %{queues: nil, oldest: %{}, trend: nil, notes: [], errors: [message], capped?: false}
    end
  end

  defp query_states(conf, states, opts) do
    aggregates = "queue, state, count(*), min(scheduled_at)"
    opts = %{opts | worker: nil}

    with {:ok, rows} <-
           query_groups(
             conf,
             aggregates,
             "queue, state, scheduled_at",
             "queue, state",
             states,
             opts
           ) do
      counts =
        for [queue, state, count, _oldest] <- rows, reduce: %{} do
          queues -> put_count(queues, queue, state, count)
        end

      oldest =
        for [queue, "available", _count, at] <- rows, into: %{}, do: {queue, datetime(conf, at)}

      {:ok, %{queues: counts, oldest: oldest, notes: capped_notes(rows, opts)}}
    end
  end

  defp put_count(queues, queue, state, count),
    do: Map.update(queues, queue, %{state => count}, &Map.put(&1, state, count))

  defp capped_notes(rows, opts) do
    totals = Enum.group_by(rows, &Enum.at(&1, 1), &Enum.at(&1, 2))

    for {state, counts} <- totals, Enum.sum(counts) >= opts.max_collect do
      "Counted the first #{opts.max_collect} #{state} jobs only."
    end
  end

  defp queue_row(queue, counts, producers, now) do
    states = counts.queues && Map.get(counts.queues, queue, %{})
    count = fn state -> states && Map.get(states, state, 0) end
    oldest = Map.get(counts.oldest, queue)

    %{
      node: node(),
      queue: queue,
      available: count.("available"),
      scheduled: count.("scheduled"),
      retryable: count.("retryable"),
      executing: count.("executing"),
      discarded: count.("discarded"),
      oldest_available_s: age(oldest, now),
      available_by_minute: counts.trend && counts.trend.(queue),
      producer_count: length(producers),
      producers: producers |> Enum.take(@producers_shown) |> Enum.map(&producer_row/1)
    }
  end

  ## Unique jobs

  defp unique_rows(conf, rows, opts) do
    by_worker = Enum.group_by(rows, &hd/1, &tl/1)
    now = DateTime.utc_now()
    options = Map.new(by_worker, fn {worker, _} -> {worker, unique_options(worker)} end)
    unknown = Enum.count(options, fn {_worker, found} -> found == :unknown end)

    rows =
      for {worker, %{} = unique} <- options,
          row <- unique_row(conf, worker, unique, by_worker[worker], now),
          do: row

    notes =
      if unknown > 0,
        do: ["#{unknown} worker modules with unfinished jobs aren't on #{node()}."],
        else: []

    capped = capped_notes(rows_by_state(by_worker), opts)

    %{
      rows: rows |> Enum.sort_by(& &1.jobs, :desc) |> Enum.take(opts.limit),
      total: length(rows),
      notes: notes ++ capped,
      truncated: capped != []
    }
  end

  defp rows_by_state(by_worker),
    do: for({worker, rows} <- by_worker, [state, count | _] <- rows, do: [worker, state, count])

  # A worker's unique options, as Oban normalizes them for a new job.
  defp unique_options(worker) do
    module = Module.safe_concat([worker])

    if Code.ensure_loaded?(module) and function_exported?(module, :__opts__, 0),
      do: Oban.Job.new(%{}, module.__opts__()).changes[:unique],
      else: :unknown
  rescue
    # No module of that name was ever loaded.
    ArgumentError -> :unknown
  end

  defp unique_row(conf, worker, unique, rows, now) do
    states = Enum.map(unique.states, &to_string/1)

    case Enum.filter(rows, fn [state | _] -> state in states end) do
      [] ->
        []

      rows ->
        latest =
          rows
          |> Enum.map(fn [_state, _count, inserted_at, scheduled_at] ->
            at = if unique.timestamp == :scheduled_at, do: scheduled_at, else: inserted_at
            datetime(conf, at)
          end)
          |> Enum.max(DateTime)

        [
          %{
            node: node(),
            worker: worker,
            jobs: rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.sum(),
            by_state: Map.new(rows, fn [state, count | _] -> {state, count} end),
            latest_at: timestamp(latest),
            conflicts: unique.period == :infinity or age(latest, now) <= unique.period,
            unique: %{
              period_s: unique.period,
              fields: unique.fields,
              keys: unique.keys,
              states: states,
              timestamp: unique.timestamp
            }
          }
        ]
    end
  end

  ## Jobs

  defp list_jobs(conf, opts, state, order, to_rows \\ &[job_row(&1)]) do
    {where, params} = filters(conf, opts)

    sql =
      "SELECT #{Enum.join(@job_columns, ", ")} FROM #{table(conf)} " <>
        "WHERE state = '#{state}'#{where} ORDER BY #{order} LIMIT #{opts.limit + 1}"

    case query(conf, sql, params, opts) do
      {:ok, found} ->
        rows = Enum.flat_map(found, &to_rows.(Oban.Repo.load(conf, Oban.Job, {@job_columns, &1})))
        more? = length(rows) > opts.limit
        rows = Enum.take(rows, opts.limit)
        note = "Listed the first #{opts.limit} #{state} jobs; there are more."
        notes = if more?, do: [note], else: []
        %{rows: rows, total: length(rows), notes: notes, truncated: more?}

      {:error, message} ->
        %{rows: [], total: 0, notes: [], errors: [message]}
    end
  end

  defp job_row(job) do
    errors = job.errors || []

    %{
      node: node(),
      id: job.id,
      worker: job.worker,
      queue: job.queue,
      state: job.state,
      attempt: job.attempt,
      max_attempts: job.max_attempts,
      priority: job.priority,
      tags: job.tags,
      inserted_at: timestamp(job.inserted_at),
      scheduled_at: timestamp(job.scheduled_at),
      attempted_at: timestamp(job.attempted_at),
      discarded_at: timestamp(job.discarded_at),
      attempted_by: attempted_by(job),
      error_count: length(errors),
      errors:
        errors
        |> Enum.sort_by(& &1["attempt"], :desc)
        |> Enum.take(@errors_shown)
        |> Enum.map(&error_row/1)
    }
  end

  defp error_row(error) do
    %{attempt: error["attempt"], at: error["at"], exception: exception(error["error"])}
  end

  # Oban keeps an error as Exception.format/3 writes it, `** (Module) message`.
  # Only a module's name, or a throw's or exit's kind, is taken from it.
  defp exception(error) when is_binary(error) do
    case Regex.run(~r/\A\*\* \(((?:[A-Z]\w*)(?:\.[A-Z]\w*)*|exit|throw)\) /, error) do
      [_, name] -> name
      nil -> "unknown"
    end
  end

  defp exception(_error), do: "unknown"

  ## Queries

  # Each state's jobs are cut on their own, so many of one state can't hide
  # another's.
  defp query_groups(conf, aggregates, columns, group_by, states, opts) do
    {where, params} = filters(conf, opts)

    jobs =
      states
      |> Enum.with_index()
      |> Enum.map_join(" UNION ALL ", fn {state, index} ->
        "SELECT * FROM (SELECT #{columns} FROM #{table(conf)} " <>
          "WHERE state = '#{state}'#{where} LIMIT #{opts.max_collect}) s#{index}"
      end)

    sql = "SELECT #{aggregates} FROM (#{jobs}) j GROUP BY #{group_by}"

    params =
      if postgres?(conf), do: params, else: List.flatten(List.duplicate(params, length(states)))

    query(conf, sql, params, opts)
  end

  defp filters(conf, opts) do
    given =
      for {column, value} <- [queue: opts.queue, worker: opts.worker], value, do: {column, value}

    where =
      given
      |> Enum.with_index(1)
      |> Enum.map_join(fn {{column, _value}, index} ->
        " AND #{column} = " <> if(postgres?(conf), do: "$#{index}", else: "?")
      end)

    {where, Keyword.values(given)}
  end

  defp table(%{prefix: prefix}) when is_binary(prefix),
    do: ~s|"#{String.replace(prefix, ~s|"|, ~s|""|)}".oban_jobs|

  defp table(_conf), do: "oban_jobs"

  defp postgres?(conf), do: conf.repo.__adapter__() == Ecto.Adapters.Postgres

  # In a process of its own, since a SQLite query runs in the caller, which
  # its timeout doesn't always free at once.
  defp query(conf, sql, params, opts) do
    timeout = max(div(opts.timeout, 2), 1)
    started = System.monotonic_time(:millisecond)
    task = Task.async(fn -> run_query(conf, sql, params, timeout) end)
    answer = Task.yield(task, timeout + div(timeout, 4)) || Task.shutdown(task, :brutal_kill)
    late? = System.monotonic_time(:millisecond) - started >= timeout

    case answer do
      {:ok, {:ok, rows}} -> {:ok, rows}
      {:ok, {:error, error}} when not late? -> {:error, query_error(error)}
      _late -> {:error, "The query of oban_jobs didn't finish in #{timeout} ms."}
    end
  end

  # On Postgres the server ends the query first, at three quarters of the
  # timeout, so the connection isn't dropped for it.
  defp run_query(conf, sql, params, timeout) do
    query = fn -> Oban.Repo.query!(conf, sql, params, log: false, timeout: timeout).rows end

    if postgres?(conf) do
      Oban.Repo.transaction(
        conf,
        fn ->
          Oban.Repo.query!(conf, "SET TRANSACTION READ ONLY", [], log: false)

          Oban.Repo.query!(
            conf,
            "SET LOCAL statement_timeout = #{max(div(timeout * 3, 4), 1)}",
            [],
            log: false
          )

          query.()
        end,
        retry: false,
        log: false,
        timeout: timeout
      )
    else
      {:ok, query.()}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, _reason -> {:error, :exit}
  end

  # Never the error's message, which can quote the query or a row.
  defp query_error(%{postgres: %{code: :query_canceled}}),
    do: "The query of oban_jobs didn't finish in time, so the database canceled it."

  defp query_error(%{postgres: %{code: code}}),
    do: "The query of oban_jobs failed: Postgrex.Error, #{code}."

  defp query_error(%{__struct__: DBConnection.ConnectionError, reason: :queue_timeout}),
    do: "The query of oban_jobs got no database connection. runtime_db_pool shows who holds them."

  defp query_error(%module{}), do: "The query of oban_jobs failed: #{inspect(module)}."
  defp query_error(:exit), do: "The query of oban_jobs failed: its connection exited."

  ## Times

  defp datetime(conf, value),
    do: Oban.Repo.load(conf, %{at: :utc_datetime_usec}, %{at: value}).at

  defp age(nil, _now), do: nil
  defp age(at, now), do: max(DateTime.diff(now, at), 0)

  defp timestamp(nil), do: nil
  defp timestamp(at), do: DateTime.to_iso8601(at)
end
