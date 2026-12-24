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
  # Bytes. A row has about 200.
  @two_rows 500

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
