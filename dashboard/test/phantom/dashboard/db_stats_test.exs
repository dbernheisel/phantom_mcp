defmodule Phantom.Dashboard.DBStatsTest do
  # Not async: one repo has a registered name, one test unloads the libraries,
  # and one starts a node, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.DBStats
  alias Phantom.DashboardTest.Library
  alias Phantom.DashboardTest.ObanRepo
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.PostgresRepo

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @hidden "SQL text is hidden unless the host enables it."

  defp open(runtime_opts \\ []) do
    session = %{
      "page" => DBStats,
      "runtime_opts" => Keyword.merge([repo: PostgresRepo], runtime_opts)
    }

    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp pick(view, query) do
    view |> element("#page-query") |> render_change(%{"query" => query})
    render_async(view, @timeout)
  end

  # PostgreSQL's answers: `columns` and `rows`, with each extension it's asked for.
  defp start_repo(columns, rows) do
    start_supervised!(
      {PostgresRepo,
       fn sql ->
         if sql =~ "pg_available_extensions",
           do: %{rows: [["1.12"]], num_rows: 1},
           else: %{columns: columns, rows: rows, num_rows: length(rows)}
       end}
    )
  end

  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  test "opens on cache hits, and says where they come from" do
    start_repo(~w[name ratio], [
      ["index hit rate", Decimal.new("0.98765432109876543210")],
      ["table hit rate", nil]
    ])

    view = open()
    assert has_element?(view, "header .meta", "PostgreSQL via ecto_psql_extras")
    assert has_element?(view, "#page-query option[selected]", "cache_hit")
    assert texts(view, "th") == ["Name", "Ratio"]
    assert texts(view, "td") == ["index hit rate", "0.9877", "table hit rate", ""]
    assert has_element?(view, "td.num", "0.9877")
  end

  @tag :tmp_dir
  test "names only the database that the rows come from", %{tmp_dir: tmp_dir} do
    start_repo(~w[name ratio], [["index hit rate", 0.99]])
    view = open()
    assert has_element?(view, "header .meta", "PostgreSQL via ecto_psql_extras")
    refute has_element?(view, "header .meta", "SQLite")

    start_supervised!(
      {ObanRepo, database: Path.join(tmp_dir, "stats.db"), pool_size: 1, log: false}
    )

    ObanRepo.query!("CREATE TABLE orders (id INTEGER PRIMARY KEY)")
    view = open(repo: ObanRepo)
    pick(view, "table_size")
    assert has_element?(view, "td", "orders")
    assert has_element?(view, "header .meta", "SQLite via ecto_sqlite3_extras")
    refute has_element?(view, "header .meta", "PostgreSQL")
  end

  test "names no database for a repo that only another node has" do
    {peer, other} = Peer.start(:dashboard_stats)
    on_exit(fn -> Peer.stop(peer, other) end)

    {:ok, _} = :erpc.call(other, Application, :ensure_all_started, [:elixir])

    :erpc.call(other, Code, :eval_string, [
      """
      defmodule Elsewhere.Repo do
        def __adapter__, do: Ecto.Adapters.Postgres
        def checkout(fun, _opts), do: fun.()
        def query!(_sql, [], _opts),
          do: %{columns: ~w[schema name size], rows: [["public", "orders", 1_258_291]], num_rows: 1}
      end

      Process.register(spawn(fn -> Process.sleep(:infinity) end), Elsewhere.Repo)
      """
    ])

    view = open(repo: Elsewhere.Repo)
    view |> element("#page-nodes") |> render_change(%{"node" => to_string(other)})
    pick(view, "table_size")

    assert texts(view, "th") == ["Schema", "Name", "Size"]
    assert texts(view, "td") == ["public", "orders", "1.2 MB"]
    refute has_element?(view, "header .meta", "via")
  end

  test "reads another statistic when it's picked" do
    start_repo(~w[schema name size], [["public", "orders", 1_258_291]])
    view = open()
    pick(view, "table_size")

    assert has_element?(view, "#page-query option[selected]", "table_size")
    # In the library's order, not the alphabet's.
    assert texts(view, "th") == ["Schema", "Name", "Size"]
    assert texts(view, "td") == ["public", "orders", "1.2 MB"]
  end

  # As `calls` does: its share of the time isn't named as the library says.
  test "shows a column that the library doesn't name after the others" do
    start_repo(~w[share calls query], [[0.150595740596825, 2520, "SELECT 1"], [nil, 60, "BEGIN"]])
    view = open()
    pick(view, "calls")

    assert texts(view, "th") == ["Calls", "Share"]
    assert texts(view, "td.num") == ["2,520", "0.1506", "60", ""]
  end

  test "offers what the library has, but not what does more than read" do
    start_repo([], [])
    offered = texts(open(), "#page-query option")

    for statistic <- ~w[cache_hit index_usage table_size locks], do: assert(statistic in offered)
    for statistic <- ~w[kill_all mandelbrot], do: refute(statistic in offered)
  end

  test "says when a statistic has no rows" do
    start_repo(~w[name ratio], [])
    view = open()
    assert has_element?(view, "p", "cache_hit has no rows.")
    refute has_element?(view, "table")
  end

  test "hides SQL text unless the host enables it" do
    start_repo(~w[pid duration query], [[42, "00:05:00", "SELECT 's3cr3t'"]])

    view = open()
    pick(view, "long_running_queries")
    assert texts(view, "th") == ["Pid", "Duration"]
    assert has_element?(view, "p", @hidden)
    refute render(view) =~ "s3cr3t"

    view = open(sql_text: true)
    pick(view, "long_running_queries")
    assert texts(view, "th") == ["Pid", "Duration", "Query"]
    assert has_element?(view, "td", "SELECT 's3cr3t'")
    refute has_element?(view, "p", @hidden)
  end

  test "highlights SQL text, whatever is in it" do
    sql = "SELECT id\n  FROM t WHERE x = '<script>alert(1)</script>'"
    start_repo(~w[pid duration query], [[42, "00:05:00", sql], [43, "00:01:00", nil]])
    view = open(sql_text: true)
    pick(view, "long_running_queries")

    # LiveViewTest leaves out the spaces between tags.
    assert [shown] = texts(view, "td:last-child code")
    assert shown == String.replace(sql, ~r/\s/, "")
    assert "FROM" in texts(view, "td code .l-keyword")
    assert has_element?(view, "td code .l-string", "<script>")
    refute has_element?(view, "td script")
    # A policy of `default-src 'self'` refuses inline styles.
    refute has_element?(view, "td [style]")
  end

  test "shows SQL text without highlights in an application without Lumis" do
    Library.unload(:lumis, Lumis)
    sql = "SELECT id\n  FROM t WHERE x = '<script>alert(1)</script>'"
    start_repo(~w[pid duration query], [[42, "00:05:00", sql]])
    view = open(sql_text: true)
    pick(view, "long_running_queries")

    assert texts(view, "td code.sql") == [sql]
    refute has_element?(view, "td code *")
  end

  test "is dimmed without a library for statistics, and names what to add" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    assert has_element?(view, "nav a", "DB stats")

    Library.unload(:ecto_psql_extras, EctoPSQLExtras)
    {:ok, view, _html} = live(build_conn(), "/runtime")
    assert has_element?(view, "nav a", "DB stats")

    Library.unload(:ecto_sqlite3_extras, EctoSQLite3Extras)
    {:ok, view, _html} = live(build_conn(), "/runtime")
    refute has_element?(view, "nav a", "DB stats")
    assert has_element?(view, "nav button[popovertarget=unavailable-db-stats]", "DB stats")

    assert has_element?(
             view,
             "#unavailable-db-stats[popover]",
             ":ecto_psql_extras for PostgreSQL"
           )

    {:ok, view, _html} = live(build_conn(), "/runtime/db-stats")
    render_async(view, @timeout)
    assert has_element?(view, "#db-stats p", ":ecto_psql_extras for PostgreSQL")
  end
end
