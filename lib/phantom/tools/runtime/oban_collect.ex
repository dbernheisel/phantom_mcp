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

  @trend_minutes 10

  # How long a job must have run before a producer that doesn't list it rules
  # it out: one that this node asked itself, and one that Met heard from. Met
  # keeps the last check of a silent producer for 30 seconds, and drops it
  # about a second later.
  @settle_s 5
  @met_settle_s 35

  @errors_shown 5
  @producers_shown 10

  ## Views

  def queues(opts) do
    with_oban(opts, fn conf ->
      producers = conf |> producers(opts) |> Enum.group_by(& &1.queue)
      counts = counts(conf, opts)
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
      asked = local_producers([conf | same_table(conf)], opts)
      heard = met_producers(conf)
      now = DateTime.utc_now()

      list_jobs(conf, opts, "executing", "attempted_at", fn job ->
        seconds = age(job.attempted_at, now)

        if seconds == nil or seconds >= opts.older_than_s,
          do: [
            Map.merge(job_row(job), %{
              executing_s: seconds,
              holder: holder(job, seconds, asked, heard, conf),
              taken_here: attempted_by(job) == conf.node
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
    local = local_producers([conf], opts)
    uuids = for producer <- local, producer.responding, do: producer.uuid
    silent = for producer <- local, not producer.responding, do: {producer.node, producer.queue}

    others =
      for producer <- met_producers(conf),
          producer.instance == instance(conf),
          producer.uuid not in uuids,
          {producer.node, producer.queue} not in silent,
          do: producer

    local ++ others
  end

  # This node's other Oban instances that work on the same table.
  defp same_table(conf) do
    table = &Map.take(&1, [:repo, :prefix, :get_dynamic_repo])

    for name <- instances(),
        name != conf.name,
        other = Oban.config(name),
        table.(other) == table.(conf),
        do: other
  end

  # Asked one by one: Oban.check_all_queues/1 exits when one doesn't answer.
  defp local_producers(confs, opts) do
    queues =
      for conf <- confs,
          queue <-
            Oban.Registry.select([{{{conf.name, {:producer, :"$1"}}, :_, :_}, [], [:"$1"]}]),
          do: {conf, queue}

    queues
    |> Task.async_stream(fn {conf, queue} -> Oban.check_queue(conf.name, queue: queue) end,
      max_concurrency: max(length(queues), 1),
      timeout: max(div(opts.timeout, 4), 1),
      on_timeout: :kill_task
    )
    |> Enum.zip_with(queues, fn
      {:ok, %{} = check}, _queue ->
        producer(Map.new(check, fn {key, value} -> {to_string(key), value} end))

      _no_answer, {conf, queue} ->
        %{producer(%{"queue" => queue, "node" => conf.node}) | responding: false}
    end)
  end

  # Of every instance Met hears from, which can include some with other names.
  defp met_producers(conf),
    do: with_met(conf, [], fn -> Enum.map(Oban.Met.checks(conf.name), &producer/1) end)

  # An instance's name as Met's checks have it.
  defp instance(%{name: name}) when is_binary(name), do: name
  defp instance(%{name: name}), do: inspect(name)

  # Met's checks name the limit `local_limit`, as Oban Pro's do.
  defp producer(check) do
    %{
      instance: check["name"],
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

  # Whether a producer still runs an executing job. Any on its node can say
  # that it does, but only that of its queue that it doesn't: a wrong
  # "orphaned" could get a job run twice.
  defp holder(job, seconds, asked, heard, conf) do
    node = attempted_by(job)
    asked = Enum.filter(asked, &(&1.node == node))
    heard = Enum.filter(heard, &(&1.node == node))
    asked_queue = Enum.filter(asked, &(&1.queue == job.queue))

    cond do
      Enum.any?(asked ++ heard, &(job.id in (&1.running || []))) ->
        "running"

      seconds == nil or seconds < @settle_s ->
        "unknown"

      asked_queue != [] ->
        if Enum.all?(asked_queue, & &1.responding), do: "orphaned", else: "unknown"

      heard_queue?(heard, job, conf) ->
        if seconds >= @met_settle_s, do: "orphaned", else: "unknown"

      asked ++ heard == [] and node != conf.node and met?(conf) ->
        "node_not_seen"

      true ->
        "unknown"
    end
  end

  defp heard_queue?(heard, job, conf),
    do: Enum.any?(heard, &(&1.queue == job.queue and &1.instance == instance(conf)))

  # The node's name, then with some engines the producer's UUID.
  defp attempted_by(%{attempted_by: [node | _]}), do: node
  defp attempted_by(_job), do: nil

  ## Counts

  defp met?(conf),
    do: Code.ensure_loaded?(Oban.Met) and is_pid(Oban.Registry.whereis(conf.name, Oban.Met))

  # Met keeps its tables in processes of its own, so a read raises one of
  # these while they restart.
  defp with_met(conf, default, read) do
    if met?(conf), do: read.(), else: default
  rescue
    _ in [ArgumentError, MatchError, RuntimeError] -> default
  end

  defp counts(conf, opts) do
    case met_counts(conf) do
      nil ->
        query_counts(conf, opts)

      {queues, trend} ->
        {oldest, notes} = oldest_available(conf, queues, opts)

        %{
          queues: queues,
          oldest: oldest,
          trend: trend,
          notes: ["Counts on #{node()} come from Oban Met." | notes],
          errors: [],
          capped?: false
        }
    end
  end

  # nil when Met isn't running or has counted nothing lately.
  defp met_counts(conf) do
    with_met(conf, nil, fn ->
      if met_latest(conf, []) != %{} do
        queues =
          for state <- @counted_states,
              {queue, count} <- met_latest(conf, state: state),
              reduce: %{} do
            queues -> put_count(queues, queue, state, count)
          end

        {queues, met_trend(conf)}
      end
    end)
  end

  # Within Met's default lookback: it adds up the counts of every node that
  # reported in it, so a longer one can count a former leader's jobs twice.
  defp met_latest(conf, filters),
    do: Oban.Met.latest(conf.name, :full_count, group: "queue", filters: filters)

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
      sql = queue_counts_sql(conf, %{"available" => 1}, opts)

      case query(conf, opts, & &1.(sql, queue_params(conf, 1, opts))) do
        {:ok, rows} ->
          {oldest(conf, rows), []}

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
        do: "Counts on #{node()} come from a query of oban_jobs: Oban Met has none.",
        else:
          "Counts on #{node()} come from a query of oban_jobs, and producers are that node's " <>
            "only: Oban Met isn't running."

    case query(conf, opts, &count_queues(&1, conf, opts)) do
      {:ok, {rows, caps}} ->
        queues =
          for [state, queue, count, _oldest] <- rows, reduce: %{} do
            queues -> put_count(queues, queue, state, count)
          end

        capped = for {state, cap} <- caps, capped?(rows, state, cap), do: capped_note(state, cap)

        %{
          queues: queues,
          oldest: oldest(conf, rows),
          trend: nil,
          notes: [note | capped],
          errors: [],
          capped?: capped != []
        }

      {:error, message} ->
        %{queues: nil, oldest: %{}, trend: nil, notes: [], errors: [message], capped?: false}
    end
  end

  # Each state's `:max_collect` is shared between the queues that have jobs in
  # it, so one queue's backlog can't hide another's.
  defp count_queues(run, conf, opts) do
    params = &queue_params(conf, &1, opts)
    found = run.(queues_sql(conf, @counted_states, opts), params.(length(@counted_states)))

    caps =
      for {state, rows} <- Enum.group_by(found, &hd/1),
          into: %{},
          do: {state, max(div(opts.max_collect, length(rows)), 1)}

    rows =
      if caps == %{},
        do: [],
        else: run.(queue_counts_sql(conf, caps, opts), params.(map_size(caps)))

    {rows, caps}
  end

  defp capped?(rows, state, cap),
    do: Enum.any?(rows, fn [of, _queue, count, _oldest] -> of == state and count >= cap end)

  defp capped_note(state, cap),
    do: "Counted at most #{cap} #{state} jobs per queue. A count of #{cap} means at least #{cap}."

  defp oldest(conf, rows),
    do: for([_, queue, _, at] <- rows, at != nil, into: %{}, do: {queue, datetime(conf, at)})

  defp put_count(queues, queue, state, count),
    do: Map.update(queues, queue, %{state => count}, &Map.put(&1, state, count))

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

    capped =
      for {state, counts} <- Enum.group_by(rows, &Enum.at(&1, 1), &Enum.at(&1, 2)),
          Enum.sum(counts) >= opts.max_collect,
          do: state

    rows =
      for {worker, %{} = unique} <- options,
          row <- unique_row(conf, worker, unique, by_worker[worker], capped, now),
          do: row

    notes =
      if unknown > 0,
        do: ["#{unknown} worker modules with unfinished jobs aren't on #{node()}."],
        else: []

    capped_notes =
      for state <- capped,
          do:
            "Counted the first #{opts.max_collect} #{state} jobs only, so workers can be missing."

    %{
      rows: rows |> Enum.sort_by(& &1.jobs, :desc) |> Enum.take(opts.limit),
      total: length(rows),
      notes: notes ++ capped_notes,
      truncated: capped != []
    }
  end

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

  defp unique_row(conf, worker, unique, rows, capped, now) do
    states = Enum.map(unique.states, &to_string/1)

    case Enum.filter(rows, fn [state | _] -> state in states end) do
      [] ->
        []

      rows ->
        partial? = Enum.any?(states, &(&1 in capped))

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
            conflicts: within?(latest, unique.period, now) or if(partial?, do: nil, else: false),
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

  defp within?(_at, :infinity, _now), do: true
  defp within?(at, period, now), do: age(at, now) <= period

  ## Jobs

  defp list_jobs(conf, opts, state, order, to_rows \\ &[job_row(&1)]) do
    {where, params} = filters(conf, opts)

    sql =
      "SELECT #{Enum.join(@job_columns, ", ")} FROM #{table(conf)} " <>
        "WHERE state = '#{state}'#{where} ORDER BY #{order} LIMIT #{opts.limit + 1}"

    case query(conf, opts, & &1.(sql, params)) do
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

    query(conf, opts, & &1.(sql, params))
  end

  # Oban's index starts with state and queue, so finding the next queue after
  # the last is one step in it, however many jobs each has.
  defp queues_cte(conf, state, name, opts) do
    {where, _params} = filters(conf, %{opts | worker: nil})
    first = "SELECT min(queue) FROM #{table(conf)} WHERE state = '#{state}'#{where}"

    "#{name}(queue) AS (#{first} UNION ALL SELECT (#{first} AND queue > #{name}.queue) " <>
      "FROM #{name} WHERE #{name}.queue IS NOT NULL)"
  end

  defp each_state(conf, states, opts, select) do
    named = Enum.with_index(states, &{&1, "q#{&2}"})
    ctes = Enum.map_join(named, ", ", fn {state, name} -> queues_cte(conf, state, name, opts) end)

    selects =
      Enum.map_join(named, " UNION ALL ", fn {state, name} ->
        "SELECT '#{state}', #{select.(state, name)} FROM #{name} WHERE #{name}.queue IS NOT NULL"
      end)

    "WITH RECURSIVE #{ctes} #{selects}"
  end

  defp queues_sql(conf, states, opts),
    do: each_state(conf, states, opts, fn _state, name -> "#{name}.queue" end)

  defp queue_counts_sql(conf, caps, opts) do
    each_state(conf, Map.keys(caps), opts, fn state, name ->
      jobs = "FROM #{table(conf)} WHERE state = '#{state}' AND queue = #{name}.queue"

      "#{name}.queue, (SELECT count(*) FROM (SELECT 1 AS one #{jobs} LIMIT #{caps[state]}) c), " <>
        "(#{oldest_sql(state, jobs)})"
    end)
  end

  # One step in the same index for each priority.
  defp oldest_sql("available", jobs) do
    by_priority =
      Enum.map_join(0..9, " UNION ALL ", fn priority ->
        "SELECT min(scheduled_at) AS oldest #{jobs} AND priority = #{priority}"
      end)

    "SELECT min(oldest) FROM (#{by_priority}) o"
  end

  defp oldest_sql(_state, jobs), do: "SELECT min(scheduled_at) #{jobs} AND 1 = 0"

  # Each state names the queue twice. Postgres's parameters are numbered.
  defp queue_params(conf, states, opts) do
    {_where, params} = filters(conf, %{opts | worker: nil})
    if postgres?(conf), do: params, else: List.flatten(List.duplicate(params, 2 * states))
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

  # Passes `queries` a function that runs one, all on one connection. In a
  # process of its own, since a SQLite query runs in the caller, which its
  # timeout doesn't always free at once.
  defp query(conf, opts, queries) do
    timeout = max(div(opts.timeout, 2), 1)
    deadline = System.monotonic_time(:millisecond) + timeout
    task = Task.async(fn -> run_queries(conf, queries, deadline) end)
    answer = Task.yield(task, timeout + div(timeout, 4)) || Task.shutdown(task, :brutal_kill)

    case answer do
      {:ok, {:ok, result}} ->
        {:ok, result}

      {:ok, {:error, error}} ->
        if time_left(deadline) > 1, do: {:error, query_error(error)}, else: late(timeout)

      nil ->
        late(timeout)
    end
  end

  defp late(timeout), do: {:error, "The query of oban_jobs didn't finish in #{timeout} ms."}

  defp time_left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp run_queries(conf, queries, deadline) do
    options = [log: false, timeout: time_left(deadline)]

    if postgres?(conf) do
      in_transaction = fn ->
        Oban.Repo.query!(conf, "SET TRANSACTION READ ONLY", [], log: false)
        queries.(&run_on_postgres(conf, &1, &2, deadline))
      end

      Oban.Repo.transaction(conf, in_transaction, [retry: false] ++ options)
    else
      in_checkout = fn ->
        queries.(&Oban.Repo.query!(conf, &1, &2, log: false, timeout: time_left(deadline)).rows)
      end

      {:ok, Oban.Repo.checkout(conf, in_checkout, options)}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, _reason -> {:error, :exit}
  end

  # The server ends the query first, at three quarters of what's left, so the
  # connection isn't dropped for it.
  defp run_on_postgres(conf, sql, params, deadline) do
    limit = max(div(time_left(deadline) * 3, 4), 1)
    Oban.Repo.query!(conf, "SET LOCAL statement_timeout = #{limit}", [], log: false)
    Oban.Repo.query!(conf, sql, params, log: false).rows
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
