defmodule Phantom.Tools.RuntimeObanTest do
  # Oban's repo is a DBConnection pool, which runtime_db_pool's tests would see.
  use ExUnit.Case, async: true, group: :db_pools

  alias Phantom.Test.ObanRepo
  alias Phantom.Test.ObanWorkers
  alias Phantom.Tools.Runtime.ObanCollect

  @moduletag :tmp_dir

  defmodule Router do
    use Phantom.Router, name: "RuntimeOban", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban], oban: Phantom.Tools.RuntimeObanTest.Oban
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeObanCapped", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban],
                        oban: Phantom.Tools.RuntimeObanTest.Oban,
                        max_rows: 2,
                        max_collect: 3
  end

  defmodule TinyRouter do
    use Phantom.Router, name: "RuntimeObanTiny", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban],
                        oban: Phantom.Tools.RuntimeObanTest.Oban,
                        max_bytes: 1_000
  end

  defmodule QuickRouter do
    use Phantom.Router, name: "RuntimeObanQuick", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban],
                        oban: Phantom.Tools.RuntimeObanTest.Oban,
                        timeout: 1_000
  end

  defmodule DefaultRouter do
    use Phantom.Router, name: "RuntimeObanDefault", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban]
  end

  import Phantom.Test

  @routers [Router, CappedRouter, TinyRouter, QuickRouter, DefaultRouter]
  @oban Phantom.Tools.RuntimeObanTest.Oban
  @oban_node "oban@test"

  setup %{tmp_dir: tmp_dir} do
    for router <- @routers, do: Phantom.Test.start(router: router)

    start_supervised!(
      {ObanRepo, database: Path.join(tmp_dir, "oban.db"), pool_size: 1, log: false}
    )

    ObanRepo.migrate!()

    start_supervised!(
      {Oban,
       name: @oban,
       node: @oban_node,
       repo: ObanRepo,
       engine: Oban.Engines.Lite,
       queues: [idle: [limit: 4, paused: true], busy: 3],
       stage_interval: :infinity,
       shutdown_grace_period: 10}
    )

    secret = "s3cr3t-#{System.unique_integer([:positive])}"
    {:ok, session: build_session(Router), secret: secret}
  end

  defp oban(session, show, args \\ %{}) do
    args = Map.put(args, :show, show)

    case call_tool(session, :runtime_oban, args, timeout: to_timeout(second: 10)) do
      %{structuredContent: content} -> content
      other -> flunk("expected structured content, got: #{inspect(other)}")
    end
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

  defp insert_job(fields) do
    now = DateTime.utc_now()

    defaults = %{
      worker: "MyApp.Worker",
      queue: "mail",
      args: %{},
      meta: %{},
      tags: [],
      errors: [],
      attempted_by: [],
      priority: 0,
      inserted_at: now,
      scheduled_at: now
    }

    ObanRepo.insert!(struct!(Oban.Job, Map.merge(defaults, Map.new(fields))))
  end

  defp error(attempt, text),
    do: %{"attempt" => attempt, "at" => "2026-12-01T00:00:0#{attempt}Z", "error" => text}

  defp eventually(fun, tries \\ 300) do
    cond do
      result = fun.() -> result
      tries > 0 -> receive after: (10 -> eventually(fun, tries - 1))
      true -> flunk("condition never held")
    end
  end

  # Runs a job that never ends, and returns it once its producer has it.
  defp run_blocking(oban, queue) do
    {:ok, job} = Oban.insert(oban, ObanWorkers.Blocking.new(%{}, queue: queue))

    # Each time, since a producer misses what's sent before it listens.
    eventually(fn ->
      Oban.Notifier.notify(oban, :insert, %{queue: to_string(queue)})
      job.id in Oban.check_queue(oban, queue: queue).running
    end)

    ObanRepo.reload!(job)
  end

  defp recorder?({_id, _pid, _type, [module]}), do: module == Oban.Met.Recorder

  defp start_same_table(name) do
    start_supervised!(
      {Oban,
       name: name,
       node: @oban_node,
       repo: ObanRepo,
       engine: Oban.Engines.Lite,
       queues: [idle: 1],
       stage_interval: :infinity,
       shutdown_grace_period: 10},
      id: name
    )
  end

  # What Met would hear from a producer on another node.
  defp store_check(instance, queue, running, node \\ "worker1") do
    Oban.Met.Examiner.store(Oban.Registry.via(@oban, Oban.Met.Examiner), %{
      "node" => node,
      "name" => inspect(instance),
      "queue" => queue,
      "uuid" => "#{node}-#{inspect(instance)}-#{queue}",
      "running" => running
    })
  end

  defp store_metric(series, value, queue, state, seconds_ago \\ 0) do
    labels = %{
      "node" => "worker1",
      "queue" => queue,
      "state" => state,
      "worker" => "MyApp.Worker"
    }

    Oban.Met.Recorder.store(Oban.Registry.via(@oban, Oban.Met.Recorder), series, value, labels,
      time: System.system_time(:second) - seconds_ago
    )
  end

  # In whole seconds, as the tool counts it.
  defp uptime_s do
    uptime = System.monotonic_time() - :erlang.system_info(:start_time)
    System.convert_time_unit(uptime, :native, :second)
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp start_met do
    start_supervised!({Oban.Met, conf: Oban.config(@oban)})
  end

  describe "queues" do
    test "counts each queue's jobs by state, with its backlog's age and its producers",
         %{session: session} do
      insert_job(queue: "idle", state: "available", scheduled_at: ago(90))
      insert_job(queue: "idle", state: "available", scheduled_at: ago(10))
      insert_job(queue: "idle", state: "scheduled", scheduled_at: ago(-60))
      insert_job(queue: "idle", state: "retryable")
      insert_job(queue: "idle", state: "discarded")
      insert_job(queue: "idle", state: "completed")
      insert_job(queue: "orphan", state: "available", scheduled_at: ago(5))

      assert %{rows: rows, truncated: false, errors: [], notes: [note]} = oban(session, "queues")

      # The deepest backlog first; a queue without jobs is listed for its producer.
      assert [idle, orphan, busy] = rows

      assert %{
               node: node,
               queue: "idle",
               available: 2,
               scheduled: 1,
               retryable: 1,
               executing: 0,
               discarded: 1,
               oldest_available_s: age,
               available_by_minute: nil,
               finished_per_min: nil,
               failed_per_min: nil,
               run_p95_ms: nil,
               wait_p95_ms: nil,
               running: 0,
               limit: 4,
               producer_count: 1,
               paused_count: 1,
               producers: [
                 %{node: @oban_node, paused: true, limit: 4, running: 0, responding: true}
               ]
             } = idle

      assert node == to_string(node())
      assert age in 90..100
      assert %{queue: "orphan", available: 1, producers: [], producer_count: 0} = orphan

      assert %{
               queue: "busy",
               available: 0,
               oldest_available_s: nil,
               producers: [%{paused: false}]
             } =
               busy

      assert note =~ "query of oban_jobs"
    end

    test "reports a producer that doesn't answer instead of waiting for it" do
      producer = Oban.Registry.whereis(@oban, {:producer, "busy"})
      :sys.suspend(producer)
      on_exit(fn -> if Process.alive?(producer), do: :sys.resume(producer) end)

      assert %{rows: rows, errors: []} =
               QuickRouter |> build_session() |> oban("queues", %{queue: "busy"})

      assert [%{queue: "busy", producers: [%{responding: false, running: nil}]}] = rows
    end

    # CappedRouter counts 3 jobs of a state, shared between its queues.
    test "a queue over the cap doesn't hide another, or its age" do
      for _ <- 1..5, do: insert_job(queue: "aaa", state: "available")
      insert_job(queue: "zzz", state: "available", scheduled_at: ago(3 * 3600))

      # The oldest is past the cap and behind a lower priority.
      insert_job(queue: "aaa", state: "available", scheduled_at: ago(7200), priority: 9)

      for queue <- ["aaa", "zzz"] do
        assert %{rows: [row], notes: notes} =
                 CappedRouter |> build_session() |> oban("queues", %{queue: queue})

        assert row.available == if(queue == "aaa", do: 3, else: 1)
        assert Enum.any?(notes, &(&1 =~ "at least")) == (queue == "aaa")
      end

      assert %{rows: [first, second], notes: notes, truncated: true} =
               CappedRouter |> build_session() |> oban("queues")

      assert [%{queue: "aaa", available: 1} = aaa, %{queue: "zzz", available: 1} = zzz] =
               Enum.sort_by([first, second], & &1.queue)

      assert aaa.oldest_available_s in 7200..7210
      assert zzz.oldest_available_s in 10_800..10_810
      assert Enum.any?(notes, &(&1 =~ "A count of 1 means at least 1"))
    end
  end

  describe "queues with Oban Met" do
    test "takes the counts from Met and says so", %{session: session} do
      for _ <- 1..3, do: insert_job(queue: "idle", state: "available", scheduled_at: ago(30))
      insert_job(queue: "idle", state: "discarded")
      start_met()

      assert %{rows: rows, notes: notes, errors: []} =
               eventually(fn ->
                 result = oban(session, "queues")
                 if Enum.any?(result.notes, &(&1 =~ "come from Oban Met")), do: result
               end)

      assert %{available: 3, discarded: 1, scheduled: 0, oldest_available_s: age} =
               row = Enum.find(rows, &(&1.queue == "idle"))

      assert age in 30..45
      assert [%{node: @oban_node, paused: true}] = row.producers
      # Met started a moment ago, so only the latest minutes hold a count.
      assert [nil | _] = row.available_by_minute
      assert 3 in row.available_by_minute
      refute Enum.any?(notes, &(&1 =~ "query of oban_jobs"))
    end

    test "says how many of a queue's jobs finish and fail, and how long they run and wait",
         %{session: session} do
      insert_job(queue: "idle", state: "available")
      start_met()
      eventually(fn -> Oban.Met.latest(@oban, :full_count) != %{} end)

      # The only count of the table is this minute's, but Met has recorded for ten.
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(97), "idle", "completed", 590)
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(2), "idle", "retryable")
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(1), "idle", "discarded")

      run = Oban.Met.Values.Sketch.new(for _ <- 1..20, do: native(200))
      wait = Oban.Met.Values.Sketch.new([native(10) | for(_ <- 1..19, do: native(3_000))])
      store_metric(:exec_time, run, "idle", "completed")
      store_metric(:wait_time, wait, "idle", "completed")

      assert %{rows: rows} = oban(session, "queues")

      assert %{finished_per_min: 10.0, failed_per_min: 0.3} =
               idle = Enum.find(rows, &(&1.queue == "idle"))

      # Within the 2% that Met's sketches are off.
      assert idle.run_p95_ms in 196..204
      assert idle.wait_p95_ms in 2_940..3_060

      assert %{finished_per_min: +0.0, failed_per_min: +0.0, run_p95_ms: nil, wait_p95_ms: nil} =
               Enum.find(rows, &(&1.queue == "busy"))
    end

    test "still says what ran once the jobs are pruned", %{session: session} do
      start_met()
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(50), "idle", "completed", 590)
      store_metric(:exec_time, Oban.Met.Values.Sketch.new([native(200)]), "idle", "completed")
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(20), "stopped", "completed")

      assert %{rows: rows, notes: [note], errors: []} = oban(session, "queues")
      assert note =~ "query of oban_jobs"

      assert %{available: 0, finished_per_min: 5.0, run_p95_ms: run} =
               Enum.find(rows, &(&1.queue == "idle"))

      assert run in 196..204

      # Also of a queue that nothing works on any more.
      assert %{producer_count: 0, finished_per_min: 2.0} =
               Enum.find(rows, &(&1.queue == "stopped"))
    end

    test "divides by the minutes since the node started, of the last ten", %{session: session} do
      start_met()
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(1_000), "idle", "completed")

      most = 1_000 / ObanCollect.rate_minutes(1, uptime_s())
      %{rows: rows} = oban(session, "queues")
      least = 1_000 / ObanCollect.rate_minutes(1, uptime_s())

      # Rounded to one decimal.
      assert %{finished_per_min: rate} = Enum.find(rows, &(&1.queue == "idle"))
      assert rate >= least - 0.1 and rate <= most + 0.1

      # A node's uptime can't be set, so these are the ones a test run can't have.
      assert ObanCollect.rate_minutes(1, 5) == 1
      assert ObanCollect.rate_minutes(1, 240) == 4.0
      assert ObanCollect.rate_minutes(1, 86_400) == 10

      # Runs from before the node started, handed over by another.
      assert ObanCollect.rate_minutes(7, 240) == 7
    end

    test "counts the jobs that Oban ran", %{session: session} do
      insert_job(queue: "idle", state: "available")
      start_met()
      eventually(fn -> Oban.Met.latest(@oban, :full_count) != %{} end)
      {:ok, _job} = Oban.insert(@oban, ObanWorkers.Unique.new(%{}, queue: :busy))

      assert %{failed_per_min: +0.0, run_p95_ms: run, wait_p95_ms: wait} =
               eventually(fn ->
                 Oban.Notifier.notify(@oban, :insert, %{queue: "busy"})
                 %{rows: [row]} = oban(session, "queues", %{queue: "busy"})
                 # Met stores a job's count before its times.
                 times? = Enum.all?([row.run_p95_ms, row.wait_p95_ms])
                 if row.finished_per_min not in [nil, 0.0] and times?, do: row
               end)

      assert is_integer(run) and is_integer(wait)
    end

    test "adds up every producer's jobs, also of those it doesn't list", %{session: session} do
      start_met()

      for n <- 1..12 do
        Oban.Met.Examiner.store(Oban.Registry.via(@oban, Oban.Met.Examiner), %{
          "node" => "worker#{n}",
          "name" => inspect(@oban),
          "queue" => "mail",
          "uuid" => "worker#{n}",
          "local_limit" => 5,
          "paused" => n <= 2,
          "running" => [n]
        })
      end

      assert %{rows: [row]} = oban(session, "queues", %{queue: "mail"})
      assert %{producer_count: 12, paused_count: 2, running: 12, limit: 60} = row
      assert length(row.producers) == 10
    end

    test "still answers from Met when the database doesn't, and says what's missing" do
      insert_job(queue: "idle", state: "available")
      start_met()
      eventually(fn -> Oban.Met.latest(@oban, :full_count) != %{} end)
      quick = build_session(QuickRouter)

      # Met drops counts it hasn't refreshed for a few seconds, so ask at once.
      drop_jobs_table()

      assert %{rows: rows, notes: notes, errors: []} = oban(quick, "queues", %{queue: "idle"})
      assert [%{available: 1, oldest_available_s: nil}] = rows
      assert Enum.any?(notes, &(&1 =~ "oldest available"))
    end

    test "lists a producer that stopped answering once, whatever Met last heard" do
      start_met()

      eventually(fn -> Enum.any?(Oban.Met.checks(@oban), &(&1["queue"] == "busy")) end)
      producer = Oban.Registry.whereis(@oban, {:producer, "busy"})
      :sys.suspend(producer)
      on_exit(fn -> if Process.alive?(producer), do: :sys.resume(producer) end)

      assert %{rows: [%{producer_count: 1, producers: [%{responding: false}]}]} =
               QuickRouter |> build_session() |> oban("queues", %{queue: "busy"})
    end

    test "gives each queue's exact age, whatever the cap" do
      for _ <- 1..5, do: insert_job(queue: "aaa", state: "available")
      insert_job(queue: "zzz", state: "available", scheduled_at: ago(3 * 3600))
      start_met()
      eventually(fn -> Oban.Met.latest(@oban, :full_count) != %{} end)

      assert %{rows: rows, notes: notes} = CappedRouter |> build_session() |> oban("queues")
      assert [%{queue: "aaa", available: 5}, %{queue: "zzz", available: 1} = zzz] = rows
      assert zzz.oldest_available_s in 10_800..10_810
      refute Enum.any?(notes, &(&1 =~ "at least"))
    end

    test "falls back to the query while Met's recorder is down", %{session: session} do
      insert_job(queue: "idle", state: "available")
      met = start_met()
      {id, _, _, _} = met |> Supervisor.which_children() |> Enum.find(&recorder?/1)
      :ok = Supervisor.terminate_child(met, id)

      assert %{rows: [%{available: 1}], errors: [], notes: [note]} =
               oban(session, "queues", %{queue: "idle"})

      assert note =~ "query of oban_jobs"
    end

    test "doesn't add a previous leader's counts to the new one's", %{session: session} do
      for _ <- 1..3, do: insert_job(queue: "idle", state: "available")
      start_met()
      eventually(fn -> Oban.Met.latest(@oban, :full_count) != %{} end)

      Oban.Met.Recorder.store(
        Oban.Registry.via(@oban, Oban.Met.Recorder),
        :full_count,
        Oban.Met.Values.Gauge.new(3),
        %{"node" => "old@leader", "queue" => "idle", "state" => "available"},
        time: System.system_time(:second) - 4
      )

      assert %{rows: [%{available: 3}]} = oban(session, "queues", %{queue: "idle"})
    end

    test "falls back to the query while Met has no counts yet", %{session: session} do
      insert_job(queue: "idle", state: "available")

      # Without a leader, Met never counts.
      start_supervised!(
        {Oban.Met, conf: Oban.config(@oban), reporter: [check_interval: to_timeout(hour: 1)]}
      )

      assert %{rows: rows, notes: [note]} = oban(session, "queues", %{queue: "idle"})
      assert [%{available: 1}] = rows
      assert note =~ "query of oban_jobs"
      refute note =~ "that node's only"
    end
  end

  describe "stuck" do
    test "lists jobs executing past the threshold, longest first, with who holds them",
         %{session: session} do
      gone = insert_job(state: "executing", attempted_at: ago(7200), attempted_by: ["gone@host"])

      ours =
        insert_job(
          state: "executing",
          queue: "idle",
          attempted_at: ago(3600),
          attempted_by: [@oban_node]
        )

      insert_job(state: "executing", attempted_at: ago(5), attempted_by: [@oban_node])

      assert %{rows: [first, second], truncated: false, errors: []} = oban(session, "stuck")

      assert %{id: id, state: "executing", attempted_by: "gone@host", holder: "unknown"} = first
      assert id == gone.id
      assert first.executing_s in 7200..7210

      # Its queue's producer on its node answers, but doesn't run it.
      assert %{id: id, holder: "orphaned"} = second
      assert id == ours.id
    end

    test "tells a job that's still running from an orphan", %{session: session} do
      run_blocking(@oban, :busy)

      assert %{rows: []} = oban(session, "stuck")
      assert %{rows: [row]} = oban(session, "stuck", %{older_than_s: 0})
      assert %{holder: "running", worker: "Phantom.Test.ObanWorkers.Blocking"} = row
    end

    test "doesn't call a job orphaned when its queue has no producer to ask", %{session: session} do
      insert_job(
        state: "executing",
        queue: "slow",
        attempted_at: ago(3600),
        attempted_by: [@oban_node]
      )

      assert %{rows: [%{holder: "unknown"}]} = oban(session, "stuck")

      # Nor when Met hears from another queue of its node, but not from its own.
      start_met()

      store_check(@oban, "other", [])

      for {queue, holder} <- [{"slow", "unknown"}, {"other", "orphaned"}] do
        insert_job(
          state: "executing",
          queue: queue,
          worker: "OnWorker1",
          attempted_at: ago(3600),
          attempted_by: ["worker1"]
        )

        assert %{rows: [%{holder: ^holder}]} =
                 oban(session, "stuck", %{queue: queue, worker: "OnWorker1"})
      end
    end

    test "with Met, finds a job another instance on its node runs", %{session: session} do
      [mine, elsewhere] =
        for _ <- 1..2,
            do:
              insert_job(
                state: "executing",
                queue: "work",
                attempted_at: ago(3600),
                attempted_by: ["worker1"]
              )

      start_met()
      store_check(@oban, "work", [])
      store_check(Module.concat(@oban, Other), "work", [mine.id])

      # Instances over other tables can be heard too, with the same job ids.
      store_check(Module.concat(@oban, Other), "work", [elsewhere.id], "worker2")

      assert %{rows: rows} = oban(session, "stuck")

      assert Map.new(rows, &{&1.id, &1.holder}) ==
               %{mine.id => "running", elsewhere.id => "orphaned"}
    end

    test "with Met, waits out a producer that may have stalled since its last check",
         %{session: session} do
      for {worker, seconds} <- [{"Recent", 25}, {"Old", 60}],
          do:
            insert_job(
              state: "executing",
              queue: "work",
              worker: worker,
              attempted_at: ago(seconds),
              attempted_by: ["worker1"]
            )

      start_met()
      store_check(@oban, "work", [])

      assert %{rows: [%{worker: "Old", holder: "orphaned"}, %{worker: "Recent", holder: recent}]} =
               oban(session, "stuck", %{older_than_s: 10})

      assert recent == "unknown"
    end

    test "stalled instances over the same table don't use up the node's time" do
      for index <- 1..4 do
        name = Module.concat(@oban, "Stalled#{index}")
        start_same_table(name)
        producer = Oban.Registry.whereis(name, {:producer, "idle"})
        :sys.suspend(producer)
        on_exit(fn -> if Process.alive?(producer), do: :sys.resume(producer) end)
      end

      insert_job(
        state: "executing",
        queue: "idle",
        attempted_at: ago(3600),
        attempted_by: [@oban_node]
      )

      assert %{rows: [%{holder: "unknown"}], errors: []} =
               QuickRouter |> build_session() |> oban("stuck")
    end

    test "finds a job another instance over the same table runs", %{session: session} do
      other = Module.concat(@oban, Other)

      start_same_table(other)
      job = run_blocking(other, :idle)
      job |> Ecto.Changeset.change(attempted_at: ago(3600)) |> ObanRepo.update!()

      assert %{rows: [%{holder: "running"}]} = oban(session, "stuck")
    end

    test "with Met, says when it hears nothing from the job's node", %{session: session} do
      insert_job(state: "executing", attempted_at: ago(7200), attempted_by: ["gone@host"])
      start_met()

      assert %{rows: [%{holder: "node_not_seen"}]} = oban(session, "stuck")
    end
  end

  describe "failed and waiting jobs" do
    test "lists retrying jobs, the next to retry first, with their error classes",
         %{session: session} do
      insert_job(state: "retryable", scheduled_at: ago(-600), attempt: 1, max_attempts: 5)

      insert_job(
        state: "retryable",
        scheduled_at: ago(-60),
        attempt: 3,
        max_attempts: 20,
        priority: 2,
        tags: ["billing"],
        worker: "MyApp.Charge",
        errors: [
          error(1, "** (RuntimeError) boom\n    (my_app 1.0) lib/a.ex:1: A.b/1"),
          error(2, "** (exit) exited in: GenServer.call(#PID<0.1.0>, :x, 5000)"),
          error(3, "something else")
        ]
      )

      assert %{rows: [soon, later], errors: []} = oban(session, "retrying")

      assert %{
               worker: "MyApp.Charge",
               queue: "mail",
               state: "retryable",
               attempt: 3,
               max_attempts: 20,
               priority: 2,
               tags: ["billing"],
               error_count: 3,
               errors: [
                 %{attempt: 3, exception: "unknown"},
                 %{attempt: 2, exception: "exit"},
                 %{attempt: 1, exception: "RuntimeError", at: "2026-12-01T00:00:01Z"}
               ]
             } = soon

      assert %{worker: "MyApp.Worker", error_count: 0, errors: []} = later
    end

    test "names the error of a job Oban itself ran", %{session: session} do
      {:ok, _} = Oban.insert(@oban, Oban.Job.new(%{}, worker: "MyApp.Missing", queue: :idle))
      assert %{failure: 1} = Oban.drain_queue(@oban, queue: :idle)

      assert %{rows: [%{attempt: 1, errors: [%{attempt: 1, exception: "RuntimeError"}]}]} =
               oban(session, "retrying")
    end

    test "lists discarded jobs, the latest first", %{session: session} do
      insert_job(state: "discarded", worker: "Old", discarded_at: ago(600))
      insert_job(state: "discarded", worker: "New", discarded_at: ago(6))

      assert %{rows: [%{worker: "New", discarded_at: at}, %{worker: "Old"}]} =
               oban(session, "discarded")

      assert {:ok, _, 0} = DateTime.from_iso8601(at)
    end

    test "lists scheduled jobs, the soonest first, so overdue ones lead", %{session: session} do
      insert_job(state: "scheduled", worker: "Later", scheduled_at: ago(-600))
      insert_job(state: "scheduled", worker: "Overdue", scheduled_at: ago(60))

      assert %{rows: [%{worker: "Overdue"}, %{worker: "Later"}]} = oban(session, "scheduled")
    end

    test "filters by queue and worker, taking them as values", %{session: session} do
      insert_job(state: "retryable", queue: "a", worker: "One")
      insert_job(state: "retryable", queue: "a", worker: "Two")
      insert_job(state: "retryable", queue: "b", worker: "One")

      assert %{rows: [%{queue: "a", worker: "One"}]} =
               oban(session, "retrying", %{queue: "a", worker: "One"})

      assert %{rows: [], errors: []} = oban(session, "retrying", %{queue: "a' OR '1'='1"})
    end
  end

  describe "unique" do
    test "counts the unfinished jobs a new unique job can conflict with", %{session: session} do
      worker = inspect(ObanWorkers.Unique)
      insert_job(worker: worker, state: "executing", attempted_at: ago(20))
      insert_job(worker: worker, state: "retryable", inserted_at: ago(900))
      # Not one of the worker's unique states.
      insert_job(worker: worker, state: "scheduled")
      # Not a unique worker, and one this node doesn't have.
      insert_job(worker: inspect(ObanWorkers.Blocking), state: "available")
      insert_job(worker: "MyApp.Unloaded", state: "available")

      assert %{rows: [row], notes: notes, errors: []} = oban(session, "unique")

      assert %{
               worker: ^worker,
               jobs: 2,
               by_state: %{"executing" => 1, "retryable" => 1},
               conflicts: true,
               unique: %{period_s: 300, keys: ["user_id"], timestamp: "inserted_at"}
             } = row

      assert Enum.any?(notes, &(&1 =~ "1 worker"))
    end

    test "says when every such job is older than the unique period", %{session: session} do
      insert_job(worker: inspect(ObanWorkers.Unique), state: "retryable", inserted_at: ago(900))
      assert %{rows: [%{jobs: 1, conflicts: false}]} = oban(session, "unique")
    end

    test "doesn't rule a conflict out from the jobs it could count" do
      for _ <- 1..4,
          do:
            insert_job(
              worker: inspect(ObanWorkers.Unique),
              state: "retryable",
              inserted_at: ago(900)
            )

      assert %{rows: [%{jobs: 3, conflicts: nil}], truncated: true} =
               CappedRouter |> build_session() |> oban("unique")
    end
  end

  test "never returns args, meta values or error text", %{session: session, secret: secret} do
    for state <- ~w[available scheduled executing retryable discarded] do
      insert_job(
        state: state,
        worker: inspect(ObanWorkers.Unique),
        args: %{secret => secret},
        meta: %{secret => secret},
        attempted_at: ago(7200),
        attempted_by: [@oban_node],
        discarded_at: ago(1),
        errors: [
          error(1, "** (RuntimeError) #{secret}"),
          error(2, secret),
          error(3, "** (#{secret}) no"),
          error(4, "x ** (RuntimeError) #{secret}")
        ]
      )
    end

    start_met()

    for show <- ~w[queues stuck retrying discarded scheduled unique] do
      assert %{rows: [_ | _]} = result = oban(session, show)
      refute JSON.encode!(result) =~ secret
    end
  end

  test "changes nothing", %{session: session} do
    for state <- ~w[available scheduled executing retryable discarded],
        do: insert_job(state: state, attempted_at: ago(7200), attempted_by: ["gone@host"])

    before = ObanRepo.all(Oban.Job)
    for show <- ~w[queues stuck retrying discarded scheduled unique], do: oban(session, show)
    assert ObanRepo.all(Oban.Job) == before
  end

  test "caps the rows and says so" do
    for _ <- 1..3, do: insert_job(state: "retryable")
    capped = build_session(CappedRouter)

    assert %{rows: [_, _], truncated: true, notes: notes} = oban(capped, "retrying")
    assert Enum.any?(notes, &(&1 =~ "first 2 retryable jobs"))
  end

  test "caps the bytes and says so" do
    for _ <- 1..10, do: insert_job(state: "retryable")

    assert %{rows: rows, truncated: true, notes: notes} =
             TinyRouter |> build_session() |> oban("retrying")

    assert length(rows) in 1..9
    assert Enum.any?(notes, &(&1 =~ "of 10 rows"))
  end

  @tag :capture_log
  test "a query that outlasts the deadline is a per-node error, with the producers still listed" do
    replace_jobs_with_slow_view()
    quick = build_session(QuickRouter)

    # One query of jobs, and one of counts.
    for show <- ~w[retrying unique] do
      assert %{rows: [], errors: [%{node: node, error: error}]} = oban(quick, show)
      assert node == to_string(node())
      assert error =~ "didn't finish in 500 ms"
    end

    assert %{rows: rows, errors: [_]} = oban(quick, "queues")
    assert %{available: nil, producers: [%{limit: 4}]} = Enum.find(rows, &(&1.queue == "idle"))
  end

  test "a failing query names its error class, never its message", %{session: session} do
    drop_jobs_table()

    assert %{rows: [], errors: [%{error: error}]} = oban(session, "retrying")
    assert error =~ "Exqlite.Error"
    refute error =~ "no such table"
  end

  @tag :capture_log
  test "without a free connection, says so" do
    test = self()

    holder =
      spawn_link(fn ->
        ObanRepo.checkout(fn ->
          send(test, :held)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :held

    assert %{rows: [], errors: [%{error: error}]} =
             QuickRouter |> build_session() |> oban("retrying")

    assert error =~ "didn't finish in 500 ms" or error =~ "got no database connection"
    send(holder, :release)
  end

  test "without the named Oban instance, says which ones run" do
    assert %{rows: [], errors: [], notes: [note]} =
             DefaultRouter |> build_session() |> oban("queues")

    assert note =~ "No Oban instance named Oban runs"
    assert note =~ inspect(@oban)
  end

  test "a node that isn't connected is a per-node error", %{session: session} do
    assert %{rows: [], errors: [%{node: "nope@nowhere", error: "not connected"}]} =
             oban(session, "stuck", %{nodes: ["nope@nowhere"]})
  end

  defp drop_jobs_table, do: ObanRepo.query!("ALTER TABLE oban_jobs RENAME TO gone_jobs")

  defp replace_jobs_with_slow_view do
    drop_jobs_table()
    columns = Enum.map_join(Oban.Job.__schema__(:fields) -- [:id, :state], ", ", &"NULL AS #{&1}")

    ObanRepo.query!("""
    CREATE VIEW oban_jobs AS
    WITH RECURSIVE n(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM n WHERE id < 50000000)
    SELECT id, CASE id WHEN 0 THEN 'retryable' ELSE 'none' END AS state, #{columns} FROM n
    """)
  end
end
