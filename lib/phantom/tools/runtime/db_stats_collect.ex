defmodule Phantom.Tools.Runtime.DbStatsCollect do
  @moduledoc false

  # Collects `runtime_db_stats` on each observed node, called over `:erpc` in a
  # process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # Ecto and the libraries that have the queries are optional. Each library
  # has `queries/1`, its queries by name, and `query/3`, which runs one.

  @compile {:no_warn_undefined, [Ecto.Repo, Postgrex.Interval]}

  @libraries %{
    Ecto.Adapters.Postgres => {EctoPSQLExtras, :ecto_psql_extras},
    Ecto.Adapters.MyXQL => {EctoMySQLExtras, :ecto_mysql_extras},
    Ecto.Adapters.SQLite3 => {EctoSQLite3Extras, :ecto_sqlite3_extras}
  }

  # Named one by one, so a query that a library adds isn't offered until it's
  # known to only read. Left out: `kill_all`, which ends connections, and
  # `mandelbrot`, which only keeps the database busy.
  @names ~w[all_locks bloat blocking cache_hit calls compile_options connections db_settings
            db_status diagnose dirty_pages_ratio duplicate_indexes extensions index_cache_hit
            index_size index_usage indexes integrity_check locks long_running_queries
            missing_fk_constraints missing_fk_indexes null_indexes outliers plugins pragma
            records_rank seq_scans sequence_number ssl_used table_cache table_cache_hit
            table_foreign_keys table_indexes_size table_schema table_size total_index_size
            total_size total_table_size unused_indexes vacuum_stats waits_for_checkpoint
            waits_for_redolog]a

  @by_name Map.new(@names, &{to_string(&1), &1})

  # Those that PostgreSQL has only with an extension.
  @extensions %{
    calls: "pg_stat_statements",
    outliers: "pg_stat_statements",
    ssl_used: "sslinfo"
  }

  # Columns with the text of statements, which can hold any value, or with a
  # column's default, which is SQL too.
  @sql_columns ~w[query query_snippet blocking_statement blocked_statement info column_default]

  @max_text 1_000

  def names, do: Enum.map(@names, &to_string/1)

  # The names of the repos that `stats/1` can ask here, with the same `allowed`.
  def repos(allowed) do
    names = allowed |> running() |> Enum.map(&inspect/1)
    names = if allowed, do: names, else: Enum.sort(names)
    %{rows: [%{node: node(), repos: names}], total: 1, notes: []}
  end

  def stats(opts) do
    Process.flag(:priority, :low)

    with {:ok, name} <- offered(opts.show),
         {:ok, repo} <- find_repo(opts.repos, opts.repo),
         {:ok, library} <- library(repo) do
      case query(library, name, repo, opts.timeout) do
        {:ok, result} -> rows(result, repo, opts)
        :unavailable -> nothing(unavailable(library, name, repo))
        {:error, message} -> %{rows: [], total: 0, notes: [], errors: [message]}
      end
    else
      {:none, note} -> nothing(note)
    end
  end

  defp nothing(note), do: %{rows: [], total: 0, notes: [note]}

  defp offered(show) do
    with :error <- Map.fetch(@by_name, show), do: {:none, "runtime_db_stats has no #{show}."}
  end

  ## Repo

  defp find_repo(allowed, name) do
    case {running(allowed), name} do
      {[], _name} ->
        {:none, "No Ecto SQL repo is running on #{node()}#{among(allowed)}."}

      {[repo], nil} ->
        {:ok, repo}

      {[repo | _], nil} when allowed != nil ->
        {:ok, repo}

      {repos, nil} ->
        {:none, "Several repos run on #{node()}. Name one in repo: #{inspect_all(repos)}."}

      {repos, name} ->
        named(repos, name)
    end
  end

  defp named(repos, name) do
    case Enum.find(repos, &(name in [inspect(&1), Atom.to_string(&1)])) do
      nil ->
        {:none,
         "#{name} isn't a running repo this tool may use on #{node()}: #{inspect_all(repos)}."}

      repo ->
        {:ok, repo}
    end
  end

  defp running(allowed), do: Enum.filter(allowed || all_running(), &running?/1)

  defp all_running do
    if Code.ensure_loaded?(Ecto.Repo), do: Ecto.Repo.all_running(), else: []
  rescue
    # Ecto isn't started.
    _error in ArgumentError -> []
  end

  # A repo started without a name is a pid, and one started under another name
  # than its module's isn't a module.
  defp running?(repo) do
    is_atom(repo) and is_pid(Process.whereis(repo)) and Code.ensure_loaded?(repo) and
      function_exported?(repo, :__adapter__, 0)
  end

  defp among(nil), do: ""
  defp among(allowed), do: ", of #{inspect_all(allowed)}"

  defp inspect_all(repos), do: Enum.map_join(repos, ", ", &inspect/1)

  ## Library

  defp library(repo) do
    adapter = repo.__adapter__()

    case @libraries do
      %{^adapter => {library, app}} ->
        if Code.ensure_loaded?(library), do: {:ok, library}, else: {:none, missing(app, repo)}

      _ ->
        {:none,
         "runtime_db_stats doesn't support #{inspect(adapter)}, which #{inspect(repo)} uses."}
    end
  end

  defp missing(app, repo) do
    "Add #{inspect(app)} to the deps in mix.exs to see the statistics of #{inspect(repo)}. " <>
      "It isn't loaded on #{node()}."
  end

  defp unavailable(EctoPSQLExtras, name, repo) when is_map_key(@extensions, name) do
    "#{name} needs PostgreSQL's #{@extensions[name]} extension, which the database of " <>
      "#{inspect(repo)} doesn't have."
  end

  defp unavailable(library, name, repo) do
    has = for {other, _module} <- library.queries(), other in @names, do: other

    "#{inspect(library)} has no #{name} for #{inspect(repo)}. It has " <>
      "#{has |> Enum.sort() |> Enum.join(", ")}."
  end

  ## Query

  # Half the node's timeout for everything a statistic asks, all on one
  # connection: some make a query for each table, and take no timeout
  # themselves. In a process of its own, since a SQLite query runs in the
  # caller, which its timeout doesn't always free at once.
  defp query(library, name, repo, timeout) do
    timeout = max(div(timeout, 2), 1)
    deadline = System.monotonic_time(:millisecond) + timeout
    task = Task.async(fn -> run(library, name, repo, timeout) end)
    answer = Task.yield(task, timeout + div(timeout, 4)) || Task.shutdown(task, :brutal_kill)

    case answer do
      {:ok, {:error, error}} ->
        if System.monotonic_time(:millisecond) < deadline,
          do: {:error, query_error(name, error)},
          else: {:error, late(name, timeout)}

      {:ok, result} ->
        result

      nil ->
        {:error, late(name, timeout)}
    end
  end

  # The checkout's timeout closes the connection, which the pool replaces, and
  # Postgrex has the server cancel the query.
  defp run(library, name, repo, timeout) do
    # A task doesn't inherit its caller's.
    Process.flag(:priority, :low)

    repo.checkout(
      fn ->
        if Map.has_key?(library.queries(repo), name),
          do: name |> library.query(repo, format: :raw) |> checked(),
          else: :unavailable
      end,
      timeout: timeout,
      log: false
    )
  rescue
    error -> {:error, error}
  catch
    :exit, _reason -> {:error, :exit}
  end

  # `diagnose` rescues whatever fails in it and logs that itself.
  defp checked(%{rows: [[false, "diagnose_error", _message]]}), do: {:error, :diagnose}
  defp checked(result), do: {:ok, result}

  defp late(name, timeout), do: "The #{name} query didn't finish in #{timeout} ms."

  # Never the error's message, which can quote the query or a value.
  defp query_error(name, %{postgres: %{code: code}}),
    do: "The #{name} query failed: Postgrex.Error, #{code}."

  defp query_error(name, %{mysql: %{code: code, name: error}}),
    do: "The #{name} query failed: MyXQL.Error, #{error || code}."

  defp query_error(name, %{__struct__: DBConnection.ConnectionError, reason: :queue_timeout}) do
    "The #{name} query got no database connection. runtime_db_pool shows who holds them."
  end

  defp query_error(name, %module{}), do: "The #{name} query failed: #{inspect(module)}."
  defp query_error(name, :exit), do: "The #{name} query failed: its connection exited."

  defp query_error(name, :diagnose),
    do: "The #{name} query failed. The reason is in the application's log."

  ## Rows

  # Filtered after the SQL is out, or a filter could tell what it says.
  defp rows(result, repo, opts) do
    rows =
      for values <- result.rows,
          row = result.columns |> Enum.zip(values) |> Map.new() |> without_sql(opts.sql_text),
          named?(row, opts.name),
          do: row

    shown =
      for row <- Enum.take(rows, opts.limit) do
        row
        |> Map.new(fn {column, value} -> {column, text(value)} end)
        |> Map.merge(%{node: node(), repo: repo})
      end

    %{rows: shown, total: length(rows), notes: []}
  end

  defp named?(_row, nil), do: true

  defp named?(row, name),
    do:
      Enum.any?(row, fn {_column, value} -> is_binary(value) and String.contains?(value, name) end)

  defp without_sql(row, true), do: row

  # This check of `diagnose` quotes the start of the slowest queries.
  defp without_sql(%{"check_name" => "outliers"} = row, false), do: %{row | "message" => nil}

  defp without_sql(row, false),
    do: Map.reject(row, fn {column, _value} -> String.downcase(column) in @sql_columns end)

  # Neither has a String.Chars implementation.
  defp text(%interval{} = value) when interval in [Postgrex.Interval, Duration],
    do: interval.to_string(value)

  # One long statement could otherwise pass the byte cap, which drops its row
  # and those after it.
  defp text(value) when is_binary(value) and byte_size(value) > @max_text do
    case String.split_at(value, @max_text) do
      {value, ""} -> value
      {start, _rest} -> start <> "..."
    end
  end

  defp text(value), do: value
end
