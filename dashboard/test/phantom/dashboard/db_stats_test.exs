defmodule Phantom.Dashboard.DBStatsTest do
  # Not async: one repo has a registered name, one test unloads the libraries,
  # and one starts a node, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.DBStats
  alias Phantom.DashboardTest.AnalyticsRepo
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

  defp pick_repo(view, repo) do
    view |> element("#page-repo") |> render_change(%{"repo" => inspect(repo)})
    render_async(view, @timeout)
  end

  defp pick_node(view, node) do
    view |> element("#page-nodes") |> render_change(%{"node" => to_string(node)})
    render_async(view, @timeout)
  end

  # A repo on a database of its own, with a table named `table`.
  defp start_sqlite(repo, tmp_dir, table) do
    database = Path.join(tmp_dir, "#{table}.db")
    start_supervised!({repo, database: database, pool_size: 1, log: false})
    repo.query!("CREATE TABLE #{table} (id INTEGER PRIMARY KEY)")
  end

  defp names(repos), do: Enum.map(repos, &inspect/1)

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

  describe "the repo picker" do
    @describetag :tmp_dir

    test "lists the repos that run, and reads the one picked", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      start_sqlite(AnalyticsRepo, tmp_dir, "visits")

      view = open(repo: nil)
      assert texts(view, "#page-repo option") == names([AnalyticsRepo, ObanRepo])
      assert has_element?(view, "#page-repo option[selected]", inspect(AnalyticsRepo))
      assert has_element?(view, "header .meta span", inspect(AnalyticsRepo))

      pick(view, "table_size")
      assert has_element?(view, "td", "visits")
      refute has_element?(view, "td", "orders")

      pick_repo(view, ObanRepo)
      assert has_element?(view, "#page-repo option[selected]", inspect(ObanRepo))
      assert has_element?(view, "header .meta span", inspect(ObanRepo))
      assert has_element?(view, "#page-query option[selected]", "table_size")
      assert has_element?(view, "td", "orders")
      refute has_element?(view, "td", "visits")

      view |> element("header button", "Refresh") |> render_click()
      render_async(view, @timeout)
      assert has_element?(view, "td", "orders")
    end

    test "stays while the repo picked is read", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      start_sqlite(AnalyticsRepo, tmp_dir, "visits")
      view = open(repo: nil)

      ObanRepo.checkout(fn ->
        view |> element("#page-repo") |> render_change(%{"repo" => inspect(ObanRepo)})
        assert has_element?(view, "[role=status]", "Loading")
        assert texts(view, "#page-repo option") == names([AnalyticsRepo, ObanRepo])
        assert has_element?(view, "#page-repo option[selected]", inspect(ObanRepo))
      end)

      render_async(view, @timeout)
    end

    test "names the repo when only one runs", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      view = open(repo: nil)
      assert has_element?(view, "header .meta span", inspect(ObanRepo))
      assert texts(view, "#page-repo option") == names([ObanRepo])
    end

    test "opens on the first of the host's repos that runs, and offers only those",
         %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      start_sqlite(AnalyticsRepo, tmp_dir, "visits")

      view = open(repo: [PostgresRepo, ObanRepo, AnalyticsRepo])
      assert texts(view, "#page-repo option") == names([ObanRepo, AnalyticsRepo])
      assert has_element?(view, "header .meta span", inspect(ObanRepo))

      view = open(repo: ObanRepo)
      assert texts(view, "#page-repo option") == names([ObanRepo])

      # As someone can send without the picker.
      pick(view, "table_size")
      pick_repo(view, AnalyticsRepo)
      assert has_element?(view, "header .meta span", inspect(ObanRepo))
      assert has_element?(view, "td", "orders")
      refute render(view) =~ "visits"
    end

    test "keeps the statistic, and says when the repo's database doesn't have it",
         %{tmp_dir: tmp_dir} do
      start_repo(~w[name ratio], [["index hit rate", 0.99]])
      start_sqlite(ObanRepo, tmp_dir, "orders")
      view = open(repo: [PostgresRepo, ObanRepo])
      assert has_element?(view, "td", "index hit rate")

      pick_repo(view, ObanRepo)
      assert has_element?(view, "#page-query option[selected]", "cache_hit")
      assert has_element?(view, ".notes", "has no cache_hit for #{inspect(ObanRepo)}")
      refute has_element?(view, "[role=alert]")
      refute has_element?(view, "table")

      pick(view, "table_size")
      pick_repo(view, PostgresRepo)
      assert has_element?(view, "#page-query option[selected]", "table_size")
      refute has_element?(view, ".notes")
    end

    test "hides the SQL text of each repo unless the host enables it", %{tmp_dir: tmp_dir} do
      start_repo(~w[pid duration query], [[42, "00:05:00", "SELECT 's3cr3t'"]])
      start_sqlite(ObanRepo, tmp_dir, "orders")

      view = open(repo: [ObanRepo, PostgresRepo])
      pick_repo(view, PostgresRepo)
      pick(view, "long_running_queries")
      assert texts(view, "th") == ["Pid", "Duration"]
      assert has_element?(view, "p", @hidden)
      refute render(view) =~ "s3cr3t"
    end

    test "takes one connection of the repo picked, and none of another", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      start_sqlite(AnalyticsRepo, tmp_dir, "visits")
      view = open(repo: [ObanRepo, AnalyticsRepo], timeout: 1_000)
      pick(view, "table_size")

      # Each pool has one connection.
      AnalyticsRepo.checkout(fn ->
        pick_repo(view, ObanRepo)
        assert has_element?(view, "td", "orders")

        pick_repo(view, AnalyticsRepo)
        assert has_element?(view, "[role=alert]", "table_size query")
        refute has_element?(view, "table")
      end)

      pick_repo(view, AnalyticsRepo)
      assert has_element?(view, "td", "visits")
      assert %{num_rows: 1} = AnalyticsRepo.query!("SELECT 1")
    end

    test "lists each node's own repos", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      {peer, other} = Peer.start(:dashboard_repos)
      on_exit(fn -> Peer.stop(peer, other) end)
      AnalyticsRepo.start_on(other, Path.join(tmp_dir, "other.db"))

      view = open(repo: nil)
      pick(view, "table_size")
      assert texts(view, "#page-repo option") == names([ObanRepo])

      pick_node(view, other)
      assert texts(view, "#page-repo option") == names([AnalyticsRepo])
      assert has_element?(view, "header .meta span", inspect(AnalyticsRepo))
      assert has_element?(view, "#page-query option[selected]", "table_size")
      assert has_element?(view, "td", "elsewhere")

      pick_node(view, "all")
      assert texts(view, "#page-repo option") == names([AnalyticsRepo, ObanRepo])

      pick_repo(view, ObanRepo)
      assert has_element?(view, "td", "orders")
      assert has_element?(view, ".notes", ~r/#{inspect(ObanRepo)} isn't .* on #{other}/)

      # The repo picked is asked again where it runs.
      pick_node(view, other)
      assert has_element?(view, "header .meta span", inspect(AnalyticsRepo))
      pick_node(view, node())
      assert has_element?(view, "header .meta span", inspect(ObanRepo))
    end

    test "waits once for a node that doesn't answer", %{tmp_dir: tmp_dir} do
      start_sqlite(ObanRepo, tmp_dir, "orders")
      {os_pid, stuck} = Peer.start_stuck(:dashboard_stuck_repos)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)

      view = open(repo: nil, timeout: 1_000)
      pick(view, "table_size")
      pick_node(view, "all")
      assert [alert] = texts(view, "[role=alert]")
      assert alert =~ ~r/Partial: #{stuck} timed out after 1 s/
      assert has_element?(view, "td", "orders")

      # What this node's database takes isn't the time that one was waited for.
      ObanRepo.checkout(fn ->
        view |> element("header button", "Refresh") |> render_click()
        render_async(view, @timeout)
      end)

      assert has_element?(view, "[role=alert]", "table_size query")
      assert has_element?(view, "[role=alert]", "#{stuck} timed out after 1 s.")

      pick_node(view, stuck)
      assert [alert] = texts(view, "[role=alert]")
      assert alert =~ "#{stuck} timed out"
      refute has_element?(view, "#page-repo")
      refute has_element?(view, "p", "Check that")
    end
  end

  test "says what to check when no repo runs" do
    view = open(repo: nil)
    assert has_element?(view, ".notes", "No Ecto SQL repo is running on #{node()}")
    assert has_element?(view, "p", "Check that")
    refute has_element?(view, "p", ":repo")
    refute has_element?(view, "#page-repo")
    refute has_element?(view, "[role=alert]")

    view = open(repo: ObanRepo)
    assert has_element?(view, ".notes", inspect(ObanRepo))
    assert has_element?(view, "p", ":repo")
    refute has_element?(view, "[role=alert]")
  end

  test "is behind the host's authorization" do
    assert build_conn() |> get("/staff/runtime/db-stats") |> response(403)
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
