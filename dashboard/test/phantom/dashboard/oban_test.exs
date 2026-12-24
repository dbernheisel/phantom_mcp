defmodule Phantom.Dashboard.ObanTest do
  # Not async: one test unloads Oban, and one starts a node, which every node
  # picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  import Phantom.DashboardTest.ObanNode, only: [insert_jobs: 3]

  alias Phantom.DashboardTest.Library
  alias Phantom.DashboardTest.ObanMigration
  alias Phantom.DashboardTest.ObanNode
  alias Phantom.DashboardTest.ObanRepo
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  # Bytes. A row has about 320.
  @two_rows 800

  defp open(path \\ "/runtime/oban") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp open_all(runtime_opts) do
    session = %{"page" => Phantom.Dashboard.Oban, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    view |> element("form[phx-change=select_node]") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    view
  end

  defp queues(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tbody td:first-child")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp start_met do
    start_supervised!({Oban.Met, conf: Oban.config()})
    eventually(fn -> Oban.Met.latest(Oban, :full_count) != %{} end)
  end

  defp eventually(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries > 0 -> receive after: (10 -> eventually(fun, tries - 1))
      true -> flunk("condition never held")
    end
  end

  defp store_metric(series, value, state, seconds_ago \\ 0) do
    labels = %{
      "node" => "worker1",
      "queue" => "mailers",
      "state" => state,
      "worker" => "MyApp.Worker"
    }

    Oban.Met.Recorder.store(Oban.Registry.via(Oban, Oban.Met.Recorder), series, value, labels,
      time: System.system_time(:second) - seconds_ago
    )
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp start_oban(%{tmp_dir: tmp_dir}) do
    database = Path.join(tmp_dir, "oban.db")
    start_supervised!({ObanRepo, database: database, pool_size: 1, log: false})
    Ecto.Migrator.up(ObanRepo, 1, ObanMigration, log: false)

    start_supervised!(
      {Oban,
       repo: ObanRepo,
       engine: Oban.Engines.Lite,
       queues: [mailers: [limit: 1, paused: true]],
       stage_interval: :infinity,
       shutdown_grace_period: 10}
    )

    :ok
  end

  describe "with an Oban instance" do
    @describetag :tmp_dir
    setup :start_oban

    test "lists the queues with their jobs by state, most available first" do
      insert_jobs("default", "available", 12)
      insert_jobs("default", "executing", 4)
      insert_jobs("mailers", "retryable", 3)

      view = open()
      assert has_element?(view, "header .meta", "2 queues, most available jobs first")
      assert has_element?(view, "tbody tr:first-child", ~r/default\s+12\s+4\s+0/)
      assert has_element?(view, "tbody tr:last-child", ~r/mailers\s+0\s+0\s+3/)
      assert has_element?(view, "td .warn", "3")
      refute has_element?(view, "td .warn", "0")
    end

    test "says how much of its limit a queue uses, whether it's paused, and its oldest wait" do
      hours_ago = DateTime.add(DateTime.utc_now(), -3, :hour)
      [job] = insert_jobs("default", "available", 1)
      job |> Ecto.Changeset.change(scheduled_at: hours_ago) |> ObanRepo.update!()

      view = open()
      assert has_element?(view, "tbody tr:first-child", ~r/default\s+1\s+0\s+0\s+none\s+3 h/)
      assert has_element?(view, "tbody tr:last-child", ~r/mailers\s+0\s+0\s+0\s+0 of 1\s+paused/)
      assert has_element?(view, "td .warn", "paused")
    end

    test "leaves out what only Oban Met knows until that runs" do
      insert_jobs("default", "available", 1)
      view = open()
      refute has_element?(view, "th", "Finished/min")
      refute has_element?(view, "svg.trend")
      refute has_element?(view, "#oban p", "Add :oban_met")

      Library.unload(:oban_met, Oban.Met)
      assert has_element?(open(), "#oban p", "Add :oban_met to the deps in mix.exs")
    end

    test "shows each queue's throughput, failures, times and last ten minutes with Oban Met" do
      insert_jobs("mailers", "available", 3)
      start_met()

      store_metric(:exec_count, Oban.Met.Values.Gauge.new(129_980), "completed", 590)
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(20), "retryable")
      run = Oban.Met.Values.Sketch.new([native(50)])
      store_metric(:exec_time, run, "completed")
      wait = Oban.Met.Values.Sketch.new([native(4_000)])
      store_metric(:wait_time, wait, "completed")

      view = open()
      assert has_element?(view, "th", "Finished/min")
      assert has_element?(view, "tbody tr", ~r/13,000\s+2\.0\s+\d\d ms\s+4 s\s*$/)
      assert has_element?(view, "td .warn", "2.0")
      assert has_element?(view, "svg.trend title", ~r/last ten minutes: .*no count, 3$/)
      assert has_element?(view, "svg.trend rect")
      refute has_element?(view, "#oban p", "Add :oban_met")
    end

    test "keeps the Oban Met columns once the jobs are pruned" do
      start_supervised!({Oban.Met, conf: Oban.config()})
      store_metric(:exec_count, Oban.Met.Values.Gauge.new(50), "completed", 590)
      assert has_element?(open(), "tbody tr", ~r/mailers\s+0\s+0\s+0\s.*5\.0\s+0\.0/s)
    end

    test "shows the queues of a node whose phantom_mcp says less about them" do
      {peer, other} = Peer.start(:dashboard_oban_older)
      on_exit(fn -> Peer.stop(peer, other) end)

      {:ok, _} = :erpc.call(other, :application, :ensure_all_started, [:elixir])

      :erpc.call(other, Code, :eval_string, [
        """
        Code.compiler_options(ignore_module_conflict: true)

        defmodule Phantom.Tools.Runtime.ObanCollect do
          def queues(_opts) do
            producer = %{node: node(), responding: true, paused: false, limit: 5, running: 1}

            row = %{
              node: node(), queue: "older", available: 7, scheduled: 0, retryable: 0,
              executing: 1, discarded: 0, oldest_available_s: 3, available_by_minute: nil,
              producer_count: 1, producers: [producer]
            }

            %{rows: [row], total: 1, notes: []}
          end
        end
        """
      ])

      for node <- [other, "all"] do
        view = open("/runtime/oban?node=#{node}")
        assert has_element?(view, "tbody tr", ~r/older\s.*7\s+1\s+0\s+–\s+3 s/s)
      end
    end

    test "names each queue's node while it shows all of them" do
      refute has_element?(open(), "th", "Node")
      view = open("/runtime/oban?node=all")
      assert has_element?(view, "tbody tr", ~r/mailers\s+#{node()}\s+0/)
    end

    test "lists the longest queues of all nodes first, and never cuts one for a shorter",
         %{tmp_dir: tmp_dir} do
      for {queue, count} <- [{"a", 9}, {"b", 6}, {"c", 5}],
          do: insert_jobs(queue, "available", count)

      {peer, other} = Peer.start(:dashboard_oban)
      on_exit(fn -> Peer.stop(peer, other) end)
      ObanNode.start(other, Path.join(tmp_dir, "other.db"), [{"x", 20}, {"y", 3}, {"z", 1}])

      view = open("/runtime/oban?node=all")
      assert has_element?(view, "header .meta", "7 queues, most available jobs first")
      assert queues(view) == ~w[x a b c y z mailers]

      view = open_all(max_rows: 3)
      assert has_element?(view, "header .meta", "Top 3 of 7, most available jobs first")
      assert queues(view) == ~w[x a b]

      # Room for two of each node's. It leaves out c, so y, which is shorter, too.
      view = open_all(max_bytes: @two_rows)
      assert has_element?(view, "header .meta", "Top 3 of 7, most available jobs first")
      assert queues(view) == ~w[x a b]
    end

    test "doesn't show jobs it couldn't count as none" do
      ObanRepo.query!("DROP TABLE oban_jobs")
      view = open()
      assert has_element?(view, "[role=alert]", "The query of oban_jobs failed")
      assert has_element?(view, "tbody tr", ~r/mailers\s+not read\s+not read\s+not read/)
    end
  end

  test "says when no instance runs" do
    view = open()
    assert has_element?(view, ".notes", "No Oban instance named Oban runs on #{node()}")
    refute has_element?(view, "table")
  end

  test "is dimmed without oban, and names what to add" do
    assert has_element?(open("/runtime"), "nav a", "Oban")

    Library.unload(:oban, Oban)
    view = open("/runtime")
    refute has_element?(view, "nav a", "Oban")
    assert has_element?(view, "nav button[popovertarget=unavailable-oban]", "Oban")
    assert has_element?(view, "#unavailable-oban[popover]", "Add :oban to the deps in mix.exs")
    assert has_element?(open(), "#oban p", "Add :oban to the deps in mix.exs")
  end
end
