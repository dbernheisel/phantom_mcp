defmodule Phantom.Tools.RuntimeDbStatsTest do
  # Its repo is a DBConnection pool, which runtime_db_pool's tests would see.
  use ExUnit.Case, async: true, group: :db_pools

  alias Phantom.Tools.Runtime

  @moduletag :tmp_dir

  defmodule Repo do
    use Ecto.Repo, otp_app: :phantom_mcp, adapter: Ecto.Adapters.SQLite3
  end

  defmodule OtherRepo do
    use Ecto.Repo, otp_app: :phantom_mcp, adapter: Ecto.Adapters.SQLite3
  end

  # Stands in for a repo of a server the suite doesn't have. The extras library
  # is the real one, and `answer` is what the database returns for its SQL.
  defmodule ServerRepo do
    defmacro __using__(adapter: adapter) do
      quote do
        def start_link(answer), do: Agent.start_link(fn -> answer end, name: __MODULE__)
        def child_spec(answer), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [answer]}}
        def __adapter__, do: unquote(adapter)
        def checkout(fun, _opts), do: fun.()
        def query!(sql, [], _opts), do: Agent.get(__MODULE__, & &1).(sql)
      end
    end
  end

  defmodule PostgresRepo do
    use ServerRepo, adapter: Ecto.Adapters.Postgres
  end

  defmodule MySQLRepo do
    use ServerRepo, adapter: Ecto.Adapters.MyXQL
  end

  defmodule TdsRepo do
    use ServerRepo, adapter: Ecto.Adapters.Tds
  end

  defmodule Router do
    use Phantom.Router, name: "RuntimeDbStats", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_stats]
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeDbStatsCapped", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_stats], max_rows: 2
  end

  defmodule TinyRouter do
    use Phantom.Router, name: "RuntimeDbStatsTiny", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_stats], max_bytes: 300
  end

  defmodule QuickRouter do
    use Phantom.Router, name: "RuntimeDbStatsQuick", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_stats], timeout: 1_000
  end

  import ExUnit.CaptureIO
  import Phantom.Test

  @routers [Router, CappedRouter, TinyRouter, QuickRouter]

  @sqlite ~w[total_size table_size index_size sequence_number pragma compile_options
             integrity_check]
  @secret "s3cr3t"

  setup do
    for router <- @routers, do: Phantom.Test.start(router: router)
    {:ok, session: build_session(Router)}
  end

  defp start_repo(%{tmp_dir: tmp_dir}, repo \\ Repo) do
    database = Path.join(tmp_dir, "#{inspect(repo)}.db")
    start_supervised!({repo, database: database, pool_size: 1, log: false})

    repo.query!("CREATE TABLE posts (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT)")
    repo.query!("CREATE INDEX posts_title ON posts (title)")
    repo.query!("INSERT INTO posts (title) VALUES ('hello')")
    # The library's first query prints a deprecation warning of its own.
    capture_io(:stderr, fn -> EctoSQLite3Extras.query(:pragma, repo, format: :raw) end)
    :ok
  end

  defp stats(session, show, args \\ %{}) do
    args = Map.put(args, :show, show)

    case call_tool(session, :runtime_db_stats, args, timeout: to_timeout(second: 10)) do
      %{structuredContent: content} -> content
      other -> flunk("expected structured content, got: #{inspect(other)}")
    end
  end

  defp direct(session, show, opts) do
    {:reply, %{structuredContent: content}, _session} =
      Runtime.runtime_db_stats(%{"show" => show}, session, opts)

    content
  end

  # Every column of the query holds the secret.
  defp secret_row(columns) do
    columns = Enum.map(columns, &to_string(&1.name))
    %{columns: columns, rows: [Enum.map(columns, fn _ -> @secret end)], num_rows: 1}
  end

  # PostgreSQL's answers: these extensions installed, then `result`.
  defp postgres(extensions, result) do
    fn sql ->
      cond do
        sql =~ "name='pg_stat_statements'" -> version("pg_stat_statements", extensions)
        sql =~ "name='sslinfo'" -> version("sslinfo", extensions)
        true -> result
      end
    end
  end

  defp version(name, extensions),
    do: %{rows: if(name in extensions, do: [["1.12"]], else: [[nil]]), num_rows: 1}

  defp mysql(result) do
    fn sql ->
      if sql =~ "SHOW VARIABLES",
        do: %{rows: [["version", "8.4.0"]], num_rows: 1},
        else: result
    end
  end

  # As in an application that doesn't depend on it.
  defp unload(app, module) do
    ebin = app |> :code.lib_dir() |> Path.join("ebin")
    Code.delete_path(ebin)
    on_exit(fn -> Code.append_path(ebin) end)
    :code.purge(module)
    :code.delete(module)
    refute Code.ensure_loaded?(module)
  end

  describe "with the repo's extras library" do
    setup :start_repo

    test "returns each statistic the library has as rows", %{session: session} do
      for show <- @sqlite do
        assert %{rows: [_ | _] = rows, errors: [], notes: [], truncated: false} =
                 stats(session, show)

        for row <- rows do
          assert row.node == to_string(node())
          assert row.repo == inspect(Repo)
          assert map_size(row) > 2
        end
      end
    end

    test "names each value by its column", %{session: session} do
      assert %{rows: rows} = stats(session, "table_size")
      assert %{"cells" => 1, "page_size" => 4096} = Enum.find(rows, &(&1["name"] == "posts"))

      assert %{rows: [%{"name" => "posts_title", "table_name" => "posts"}]} =
               stats(session, "index_size")

      assert %{rows: [%{"message" => "ok"}]} = stats(session, "integrity_check")
    end

    test "caps the rows and says so", %{session: session} do
      capped = build_session(CappedRouter)
      assert %{rows: [_, _], truncated: true, notes: [note]} = stats(capped, "total_size")
      assert note =~ "Showing 2 of 11 rows"

      assert %{rows: [_], truncated: true} = stats(session, "total_size", %{limit: 1})
    end

    test "caps the bytes and says so" do
      assert %{rows: rows, truncated: true, notes: [note]} =
               TinyRouter |> build_session() |> stats("total_size")

      assert length(rows) in 1..10
      assert note =~ "of 11 rows"
    end

    test "finds the rows with a name before it caps them" do
      capped = build_session(CappedRouter)

      assert %{rows: [%{"name" => "pages: leaf"}], truncated: false, notes: []} =
               stats(capped, "total_size", %{name: "leaf"})

      assert %{rows: [_, _], notes: ["Showing 2 of 6 rows."]} =
               stats(capped, "total_size", %{name: "pages"})
    end

    test "says which statistics the database has when it lacks the one asked for",
         %{session: session} do
      assert %{rows: [], errors: [], notes: [note]} = stats(session, "locks")
      assert note =~ "locks"
      for show <- @sqlite, do: assert(note =~ show)
    end

    test "a failing query names its error class, never its message", %{session: session} do
      Repo.query!("CREATE VIEW dbstat AS SELECT 1 AS other")

      assert %{rows: [], errors: [%{node: node, error: error}]} = stats(session, "table_size")
      assert node == to_string(node())
      assert error =~ "Exqlite.Error"
      refute error =~ "no such column"
    end

    @tag :capture_log
    test "a slow query is cut off, and the pool's only connection comes back" do
      # A view hides SQLite's own dbstat table, which the library reads.
      Repo.query!("""
      CREATE VIEW dbstat AS
      WITH RECURSIVE n(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM n)
      SELECT 'none' AS name, id AS payload, 0 AS unused, 0 AS pgsize, 0 AS ncell,
        0 AS pageno, 0 AS mx_payload, id = 0 AS aggregate FROM n
      """)

      quick = build_session(QuickRouter)

      for _ <- 1..2 do
        assert %{rows: [], errors: [%{error: error}]} = stats(quick, "table_size")
        assert error =~ "didn't finish in 500 ms"
      end

      assert %{rows: [[1]]} = Repo.query!("SELECT 1", [], queue_target: to_timeout(second: 5))
      assert %{rows: [%{"message" => "ok"}], errors: []} = stats(quick, "integrity_check")
    end

    @tag :capture_log
    test "without a free connection, says so" do
      test = self()

      holder =
        spawn_link(fn ->
          Repo.checkout(fn ->
            send(test, :held)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :held

      assert %{rows: [], errors: [%{error: error}]} =
               QuickRouter |> build_session() |> stats("table_size")

      assert error =~ "didn't finish in 500 ms" or error =~ "got no database connection"
      send(holder, :release)
    end
  end

  describe "without the repo's extras library" do
    test "names the one to add for SQLite", %{session: session} = context do
      start_repo(context)
      unload(:ecto_sqlite3_extras, EctoSQLite3Extras)

      assert %{rows: [], errors: [], notes: [note]} = stats(session, "table_size")
      assert note =~ "Add :ecto_sqlite3_extras"
    end

    test "names the one to add for PostgreSQL and MySQL", %{session: session} do
      start_supervised!({PostgresRepo, &flunk/1})
      start_supervised!({MySQLRepo, &flunk/1})
      unload(:ecto_psql_extras, EctoPSQLExtras)
      unload(:ecto_mysql_extras, EctoMySQLExtras)

      assert %{rows: [], notes: [note]} = direct(session, "locks", repo: PostgresRepo)
      assert note =~ "Add :ecto_psql_extras"
      assert %{rows: [], notes: [note]} = direct(session, "locks", repo: MySQLRepo)
      assert note =~ "Add :ecto_mysql_extras"
    end

    test "says when there's none for the database", %{session: session} do
      start_supervised!({TdsRepo, &flunk/1})
      assert %{rows: [], notes: [note]} = direct(session, "table_size", repo: TdsRepo)
      assert note =~ "Ecto.Adapters.Tds"
    end
  end

  describe "SQL text" do
    @sql_columns [
      {"locks", ["query_snippet"]},
      {"all_locks", ["query_snippet"]},
      {"long_running_queries", ["query"]},
      {"blocking", ["blocking_statement", "blocked_statement"]},
      {"calls", ["query"]},
      {"outliers", ["query"]},
      {"table_schema", ["column_default"]}
    ]

    for {show, columns} <- @sql_columns do
      test "is left out of PostgreSQL's #{show} unless sql_text is set", %{session: session} do
        show = unquote(show)
        module = Map.fetch!(postgres_queries(), String.to_existing_atom(show))
        result = secret_row(module.info().columns)
        start_supervised!({PostgresRepo, postgres(["pg_stat_statements"], result)})

        assert %{rows: [row], errors: []} = direct(session, show, repo: PostgresRepo)

        assert Enum.sort(Map.keys(row) -- [:node, :repo]) ==
                 Enum.sort(result.columns -- unquote(columns))

        assert %{rows: [row]} = direct(session, show, repo: PostgresRepo, sql_text: true)
        for column <- unquote(columns), do: assert(row[column] == @secret)
      end
    end

    for {show, column} <- [{"connections", "info"}, {"long_running_queries", "query"}] do
      test "is left out of MySQL's #{show} unless sql_text is set", %{session: session} do
        show = unquote(show)
        module = Map.fetch!(EctoMySQLExtras.queries(), String.to_existing_atom(show))
        result = secret_row(module.info().columns)
        # MySQL can name a column of its own tables in capitals.
        capitals =
          Map.update!(result, :columns, &Enum.map(&1, fn name -> String.upcase(name) end))

        start_supervised!({MySQLRepo, mysql(capitals)})

        assert %{rows: [row], errors: []} = direct(session, show, repo: MySQLRepo)
        refute Map.has_key?(row, String.upcase(unquote(column)))
        assert map_size(Map.drop(row, [:node, :repo])) == length(result.columns) - 1

        assert %{rows: [row]} = direct(session, show, repo: MySQLRepo, sql_text: true)
        assert row[String.upcase(unquote(column))] == @secret
      end
    end

    test "is left out of diagnose, which quotes the slowest queries", %{session: session} do
      # The library's own report, with an outlier.
      stub = fn sql ->
        cond do
          sql =~ "name='pg_stat_statements'" ->
            version("pg_stat_statements", ["pg_stat_statements"])

          sql =~ "name='sslinfo'" ->
            version("sslinfo", [])

          sql =~ "hit rate" ->
            %{rows: [["index hit rate", nil], ["table hit rate", nil]]}

          sql =~ "pg_stat_statements" ->
            %{rows: [[@secret, nil, 99.0, 1, nil]]}

          true ->
            %{rows: []}
        end
      end

      start_supervised!({PostgresRepo, stub})

      assert %{rows: rows, errors: []} = result = direct(session, "diagnose", repo: PostgresRepo)
      refute JSON.encode!(result) =~ @secret
      assert %{"ok" => false, "message" => nil} = check(rows, "outliers")
      assert %{"message" => "No bloated" <> _} = check(rows, "bloat")

      assert %{rows: rows} = direct(session, "diagnose", repo: PostgresRepo, sql_text: true)
      assert check(rows, "outliers")["message"] =~ @secret
    end

    test "can't be searched while it's left out", %{session: session} do
      result = %{columns: ["query", "calls"], rows: [[@secret, 1]], num_rows: 1}
      start_supervised!({PostgresRepo, postgres(["pg_stat_statements"], result)})
      args = %{"show" => "calls", "name" => @secret}

      for {sql_text, count} <- [{false, 0}, {true, 1}] do
        {:reply, %{structuredContent: %{rows: rows}}, _session} =
          Runtime.runtime_db_stats(args, session, repo: PostgresRepo, sql_text: sql_text)

        assert length(rows) == count
      end
    end

    test "is cut when it's long", %{session: session} do
      long = String.duplicate("é", 100_000)
      result = %{columns: ["query", "calls"], rows: [[long, 1]], num_rows: 1}
      start_supervised!({PostgresRepo, postgres(["pg_stat_statements"], result)})

      assert %{rows: [%{"query" => query, "calls" => 1}], truncated: false} =
               direct(session, "outliers", repo: PostgresRepo, sql_text: true)

      assert String.length(query) == 1_003
      assert String.ends_with?(query, "é...")
    end
  end

  describe "the statistics offered" do
    test "are the libraries' own, without kill_all and mandelbrot" do
      libraries = [postgres_queries(), EctoMySQLExtras.queries(), EctoSQLite3Extras.queries()]
      theirs = libraries |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.map(&to_string/1)

      assert Enum.sort(offered()) == Enum.sort(theirs -- ["kill_all", "mandelbrot"])
    end

    test "refuse kill_all and mandelbrot, also from a handler of the application's own",
         %{session: session} do
      start_supervised!({PostgresRepo, &flunk/1})

      for show <- ~w[kill_all mandelbrot] do
        assert {:jsonrpc_error, %{code: -32602}} =
                 call_tool(session, :runtime_db_stats, %{show: show})

        assert %{rows: [], notes: [note]} = direct(session, show, repo: PostgresRepo)
        assert note =~ "has no #{show}"
      end
    end

    test "don't name kill_all or mandelbrot as an alternative", %{session: session} do
      start_supervised!({PostgresRepo, postgres([], %{rows: []})})

      assert %{rows: [], notes: [note]} = direct(session, "pragma", repo: PostgresRepo)
      assert note =~ "cache_hit"
      refute note =~ "kill_all"
      refute note =~ "mandelbrot"
    end

    test "say which extension PostgreSQL needs", %{session: session} do
      start_supervised!({PostgresRepo, postgres([], %{rows: []})})

      for {show, extension} <- [
            {"calls", "pg_stat_statements"},
            {"outliers", "pg_stat_statements"},
            {"ssl_used", "sslinfo"}
          ] do
        assert %{rows: [], errors: [], notes: [note]} = direct(session, show, repo: PostgresRepo)
        assert note =~ extension
      end
    end
  end

  test "shows PostgreSQL's intervals and decimals as text", %{session: session} do
    interval = %Postgrex.Interval{secs: 75, microsecs: 500_000}
    columns = ~w[blocked_duration blocking_duration ratio]
    row = [interval, Duration.new!(second: 75), Decimal.new("0.99")]
    start_supervised!({PostgresRepo, postgres([], %{columns: columns, rows: [row]})})

    assert %{rows: [row]} = direct(session, "blocking", repo: PostgresRepo)
    assert row["blocked_duration"] == Postgrex.Interval.to_string(interval)
    assert row["blocking_duration"] == Duration.to_string(Duration.new!(second: 75))
    assert row["ratio"] == "0.99"
  end

  test "the process that runs the queries has low priority", %{session: session} do
    test = self()

    start_supervised!(
      {PostgresRepo,
       fn sql ->
         send(test, Process.info(self(), :priority))
         postgres([], %{columns: ["name"], rows: []}).(sql)
       end}
    )

    assert %{errors: []} = direct(session, "table_size", repo: PostgresRepo)
    assert_received {:priority, :low}
    refute_received {:priority, :normal}
  end

  # MyXQL has names for a few codes only.
  for {code, name, shown} <- [
        {1205, :ER_LOCK_WAIT_TIMEOUT, "ER_LOCK_WAIT_TIMEOUT"},
        {1142, nil, "1142"}
      ] do
    test "a failing MySQL query shows the server's #{shown}, never its message",
         %{session: session} do
      error = %MyXQL.Error{message: @secret, mysql: %{code: unquote(code), name: unquote(name)}}
      start_supervised!({MySQLRepo, fn _sql -> raise error end})

      assert %{rows: [], errors: [%{error: error}]} =
               direct(session, "index_size", repo: MySQLRepo)

      assert error == "The index_size query failed: MyXQL.Error, #{unquote(shown)}."
    end
  end

  @tag :capture_log
  test "a report the library couldn't make is an error", %{session: session} do
    start_supervised!({PostgresRepo, fn _sql -> raise @secret end})

    assert %{rows: [], errors: [%{error: error}]} =
             direct(session, "diagnose", repo: PostgresRepo)

    refute error =~ @secret

    stop_supervised!(PostgresRepo)
    # The lookup of extensions answers, so diagnose itself fails and rescues.
    start_supervised!({PostgresRepo, postgres([], %{rows: :broken})})

    assert %{rows: [], errors: [%{error: error}]} =
             direct(session, "diagnose", repo: PostgresRepo)

    assert error =~ "application's log"
  end

  describe "the repo" do
    test "is the one that runs, or the one named", %{session: session} = context do
      start_repo(context)
      assert %{rows: [_ | _]} = stats(session, "table_size")

      start_repo(context, OtherRepo)
      assert %{rows: [], errors: [], notes: [note]} = stats(session, "table_size")
      assert note =~ inspect(Repo)
      assert note =~ inspect(OtherRepo)

      OtherRepo.query!("CREATE TABLE only_here (id INTEGER)")
      assert %{rows: rows} = stats(session, "table_size", %{repo: inspect(OtherRepo)})
      assert "only_here" in Enum.map(rows, & &1["name"])
    end

    test "is the first listed, and a call can't name another", %{session: session} = context do
      start_repo(context)
      start_repo(context, OtherRepo)
      Repo.query!("CREATE TABLE only_here (id INTEGER)")

      assert %{rows: rows} = direct(session, "table_size", repo: [Repo, OtherRepo])
      assert "only_here" in Enum.map(rows, & &1["name"])

      args = %{"show" => "table_size", "repo" => inspect(Repo)}

      assert {:reply, %{structuredContent: %{rows: [], notes: [note]}}, _session} =
               Runtime.runtime_db_stats(args, session, repo: OtherRepo)

      assert note =~ "#{inspect(Repo)} isn't"
      assert note =~ inspect(OtherRepo)
    end

    test "can be missing", %{session: session} do
      assert %{rows: [], errors: [], notes: [note]} = stats(session, "table_size")
      assert note =~ "No Ecto SQL repo is running"

      assert %{rows: [], notes: [note]} = direct(session, "table_size", repo: Repo)
      assert note =~ "No Ecto SQL repo is running"
    end
  end

  describe "db_repos" do
    test "lists each node's running repos by name", context do
      assert {:ok, %{rows: [%{repos: []}], notes: [], errors: []}} = Runtime.db_repos()

      start_repo(context, OtherRepo)
      start_repo(context)
      repos = [inspect(OtherRepo), inspect(Repo)]
      local = to_string(node())
      assert {:ok, %{rows: [%{node: ^local, repos: ^repos}]}} = Runtime.db_repos()
    end

    test "lists only those in :repo, in its order", context do
      start_repo(context, OtherRepo)
      start_repo(context)

      assert repos(repo: [Repo, PostgresRepo, OtherRepo]) == [inspect(Repo), inspect(OtherRepo)]
      assert repos(repo: Repo) == [inspect(Repo)]
      assert repos(repo: PostgresRepo) == []
    end

    test "says which node didn't answer" do
      assert {:ok, %{rows: [], errors: [%{node: "nope@nowhere", error: "not connected"}]}} =
               Runtime.db_repos(%{"nodes" => ["nope@nowhere"]})
    end

    defp repos(opts) do
      {:ok, %{rows: [%{repos: repos}]}} = Runtime.db_repos(%{}, opts)
      repos
    end
  end

  test "a node that isn't connected is a per-node error", %{session: session} do
    assert %{rows: [], errors: [%{node: "nope@nowhere", error: "not connected"}]} =
             stats(session, "table_size", %{nodes: ["nope@nowhere"]})
  end

  defp check(rows, name), do: Enum.find(rows, &(&1["check_name"] == name))

  # With those that need an extension.
  defp postgres_queries do
    Map.merge(EctoPSQLExtras.queries(), %{
      calls: EctoPSQLExtras.Calls17,
      outliers: EctoPSQLExtras.Outliers17,
      ssl_used: EctoPSQLExtras.SSLUsed
    })
  end

  defp offered do
    [tool] = Router.__phantom__(:info).tools
    Phantom.Tool.JSONSchema.to_json(tool.input_schema).properties.show.enum
  end
end
