defmodule Phantom.Dashboard.DBPoolTest do
  # Not async: the page lists every pool of the node.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Library
  alias Phantom.DashboardTest.StubConnection

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @long to_timeout(minute: 1)

  defp open(path \\ "/runtime/db-pool") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp start_pool(name, size, opts \\ []) do
    opts =
      [name: name, pool_size: size, queue_target: @long, queue_interval: @long] ++
        [idle_interval: @long, backoff_min: @long, backoff_max: @long] ++ opts

    start_supervised!(DBConnection.child_spec(StubConnection, opts), id: name)
    connected = if opts[:refuse], do: 0, else: size
    wait_for(name, &(&1.ready_conn_count == connected))
  end

  defp wait_for(pool, ready?) do
    [metrics] = DBConnection.get_connection_metrics(pool)

    if not ready?.(metrics) do
      receive after: (5 -> wait_for(pool, ready?))
    end
  end

  defp hold(pool) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         DBConnection.run(pool, fn _conn ->
           send(test, :holding)
           Process.sleep(:infinity)
         end)
       end},
      id: make_ref()
    )

    assert_receive :holding
  end

  defp queue(pool, callers) do
    for _caller <- 1..callers do
      start_supervised!({Task, fn -> DBConnection.run(pool, fn _conn -> :ok end) end},
        id: make_ref()
      )
    end

    wait_for(pool, &(&1.checkout_queue_length == callers))
  end

  # The squares in the pool's box, and the dots outside it.
  defp connections(view), do: drawn(view, ".connections i", &LazyHTML.attribute(&1, "class"))
  defp queued(view), do: view |> drawn(".queue i", &[&1]) |> length()

  defp drawn(view, selector, fun) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.flat_map(fun)
  end

  test "draws a pool's connections in its box, those checked out first" do
    start_pool(MyApp.Repo, 3)
    hold(MyApp.Repo)
    view = open()

    assert has_element?(view, "header .meta", "MyApp.Repo")
    assert has_element?(view, "h2", "MyApp.Repo")
    assert connections(view) == ["used", "idle", "idle"]
    assert has_element?(view, ".pool p", ~r/1 of 3\s+checked out/)
    assert queued(view) == 0
    assert has_element?(view, ".pool p", "Nobody waiting")
  end

  test "draws the callers that wait outside the box, and says how long the longest has" do
    start_pool(MyApp.Repo, 1)
    hold(MyApp.Repo)
    queue(MyApp.Repo, 2)
    view = open()

    assert connections(view) == ["used"]
    assert queued(view) == 2
    assert has_element?(view, ".pool.busy p.warn", ~r/^\s*2 waiting, the longest for \d+ ms\s*$/)
  end

  test "keeps to what it shows when more wait than the runtime lists" do
    start_pool(MyApp.Repo, 1)
    hold(MyApp.Repo)
    queue(MyApp.Repo, 101)
    view = open()

    assert has_element?(view, ".pool p", "101 waiting, the longest for")
    assert queued(view) == 100
    refute has_element?(view, ".notes")
  end

  @tag :capture_log
  test "says how many connections aren't connected" do
    start_pool(MyApp.Repo, 2, refuse: true)

    view = open()

    assert connections(view) == ["unconnected", "unconnected"]
    assert has_element?(view, ".pool p", ~r/0 of 2\s+checked out/)
    assert has_element?(view, ".pool p.warn", "2 not connected")
  end

  test "shows each pool, with its node while it shows all of them" do
    start_pool(MyApp.Repo, 1)
    start_pool(MyApp.Replica, 1)
    view = open()
    assert has_element?(view, "header .meta", "2 pools")
    assert has_element?(view, "h2", ~r/^\s*MyApp.Replica\s*$/)

    assert has_element?(open("/runtime/db-pool?node=all"), "h2", ~r/MyApp.Replica\s+#{node()}/)
  end

  test "says when no pool runs" do
    view = open()
    assert has_element?(view, ".notes", "No DBConnection pools are running on #{node()}")
    refute has_element?(view, ".pool")
  end

  test "is dimmed without DBConnection, and names what to add" do
    assert has_element?(open("/runtime"), "nav a", "DB pool")

    Library.unload(:db_connection, DBConnection)
    view = open("/runtime")
    refute has_element?(view, "nav a", "DB pool")
    assert has_element?(view, "nav button[popovertarget=unavailable-db-pool]", "DB pool")
    assert has_element?(view, "#unavailable-db-pool[popover]", "Add :ecto_sql to the deps")
    assert has_element?(open(), "#db-pool p", "Add :ecto_sql to the deps in mix.exs")
  end
end
