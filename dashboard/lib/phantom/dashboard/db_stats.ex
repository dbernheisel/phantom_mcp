defmodule Phantom.Dashboard.DBStats do
  @moduledoc """
  The dashboard's DB stats page: one of the statistics your database keeps at a
  time, such as cache hits, index use, table sizes or locks. They come from
  `ecto_psql_extras`, `ecto_mysql_extras` or `ecto_sqlite3_extras`, whichever
  your application has.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.DBStats} id="db-stats" />

  It asks one Ecto repo at a time, and offers each one that runs on the node.
  It leaves out the SQL of statements, which can hold any value, until you
  allow it. To offer only some repos, name one or a list of them. The page opens
  on the first that runs:

      <.live_component
        module={Phantom.Dashboard.DBStats}
        id="db-stats"
        runtime_opts={[repo: [MyApp.Repo, MyApp.AnalyticsRepo], sql_text: true]}
      />

  `runtime_opts` takes the other options of `Phantom.Tools.Runtime` too.
  """
  use Phoenix.LiveComponent

  @compile {:no_warn_undefined, Lumis}

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @libraries [
    {EctoPSQLExtras, Ecto.Adapters.Postgres, "PostgreSQL via ecto_psql_extras"},
    {EctoMySQLExtras, Ecto.Adapters.MyXQL, "MySQL via ecto_mysql_extras"},
    {EctoSQLite3Extras, Ecto.Adapters.SQLite3, "SQLite via ecto_sqlite3_extras"}
  ]

  # The queries that a library lists only for a database with the extension they
  # need. The runtime says which one that is.
  @with_extensions %{
    EctoPSQLExtras => %{
      calls: EctoPSQLExtras.Calls,
      outliers: EctoPSQLExtras.Outliers,
      ssl_used: EctoPSQLExtras.SSLUsed
    }
  }

  # The runtime refuses both.
  @not_offered [:kill_all, :mandelbrot]

  @opens_on ~w[cache_hit table_size]

  # The columns that the runtime returns only with `sql_text: true`.
  @sql_columns ~w[query query_snippet blocking_statement blocked_statement info column_default]

  @doc false
  # Whether this node can show the page. Another node may differ.
  def available?, do: loaded() != []

  @doc false
  def how_to_add do
    "The DB stats page shows statistics your database keeps, through a library this " <>
      "application doesn't have. Add :ecto_psql_extras for PostgreSQL, :ecto_mysql_extras for " <>
      "MySQL or :ecto_sqlite3_extras for SQLite to the deps in mix.exs."
  end

  @impl true
  def mount(socket) do
    queries = queries()
    names = queries |> Map.keys() |> Enum.sort()
    query = Enum.find(@opens_on, hd(names ++ @opens_on), &(&1 in names))

    {:ok,
     assign(socket,
       queries: queries,
       names: names,
       query: query,
       sort: nil,
       repo: nil,
       repos: []
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("select_query", %{"query" => query}, socket)
      when is_map_key(socket.assigns.queries, query),
      do: {:noreply, socket |> assign(query: query, sort: nil) |> read_other_stats()}

  def handle_event("select_repo", %{"repo" => repo}, socket),
    do: {:noreply, socket |> assign(repo: repo) |> read_other_stats()}

  def handle_event("sort", %{"by" => "" <> by}, socket),
    do: {:noreply, assign(socket, sort: toggle_sort(sort_now(socket.assigns), by))}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  # None is picked while the table shows the database's own order, which can be a column's.
  defp sort_now(%{stats: %{ok?: true, result: %{rows: [_ | _] = rows}}} = assigns),
    do: sorted(rows, assigns.queries[assigns.query], assigns.sort, assigns.selected == "all").sort

  defp sort_now(assigns), do: assigns.sort

  defp read(socket), do: socket |> assign(repos: []) |> read_stats([])

  # The repos stay to pick from while it reads, since they're the same node's.
  defp read_other_stats(socket) do
    {repos, _repo} = offered_repos(socket.assigns)
    socket |> assign(repos: repos) |> read_stats(keep: false)
  end

  defp read_stats(%{assigns: %{query: query, repo: repo}} = socket, keep),
    do: Page.read(socket, :stats, &read_repo/2, %{"show" => query, "repo" => repo}, keep)

  # Asks only the nodes that said which repos they run, so that one that doesn't
  # answer is waited for once.
  defp read_repo(%{"repo" => picked} = args, opts) do
    {took, running} = :timer.tc(fn -> read_running(args, opts) end, :millisecond)

    with {:ok, running} <- running do
      repos = in_order(Enum.flat_map(running.rows, & &1.repos), opts[:repo])
      repo = if picked in repos, do: picked, else: List.first(repos)
      args = %{args | "repo" => repo, "nodes" => Enum.map(running.rows, & &1.node)}

      with {:ok, result} <- read_answered(args, opts, running) do
        errors = Enum.map(running.errors, &Map.put(&1, :took_ms, took)) ++ result.errors
        {:ok, Map.merge(result, %{errors: errors, repos: repos, repo: repo})}
      end
    end
  end

  # Without the caps that the host sets for the rows of a statistic.
  defp read_running(args, opts),
    do: args |> Map.take(["nodes"]) |> Runtime.db_repos(Keyword.take(opts, [:repo, :timeout]))

  # The runtime takes no nodes as this one.
  defp read_answered(%{"nodes" => []}, _opts, running), do: {:ok, %{running | errors: []}}
  defp read_answered(args, opts, _running), do: read_highlighted(args, opts)

  # Each repo once, as nodes can run the same ones: in the host's order, or by name.
  defp in_order(repos, nil), do: repos |> Enum.uniq() |> Enum.sort()

  defp in_order(repos, allowed),
    do: for(repo <- List.wrap(allowed), name = inspect(repo), name in repos, do: name)

  # The repos to pick from, and the one picked.
  defp offered_repos(%{stats: %{ok?: true, result: result}}), do: {result.repos, result.repo}
  defp offered_repos(%{repos: repos, repo: repo}), do: {repos, repo}

  # Only in an application that has Lumis. While it reads and not when it
  # renders, since the first SQL that a node highlights waits for Lumis to
  # compile its parser. The SQL itself stays, for the column to sort by.
  defp read_highlighted(args, opts) do
    with {:ok, result} <- Page.read_whole(&Runtime.db_stats/2, args, opts) do
      if Code.ensure_loaded?(Lumis),
        do: {:ok, %{result | rows: Enum.map(result.rows, &highlight/1)}},
        else: {:ok, result}
    end
  end

  defp highlight(row) do
    highlighted =
      for {column, "" <> sql} <- row, sql?(column), into: %{}, do: {column, highlight_sql(sql)}

    Map.put(row, :highlighted, highlighted)
  end

  defp highlight_sql(sql) do
    case Lumis.highlight(sql, formatter: {:html_linked, language: "sql", structure: :inline}) do
      {:ok, html} -> {:safe, html}
      {:error, _error} -> sql
    end
  end

  defp sql?(column), do: is_binary(column) and String.downcase(column) in @sql_columns

  defp loaded,
    do: for({library, _, _} <- @libraries, Code.ensure_loaded?(library), do: library)

  # Each query's name, with the module that says what its columns are for each
  # library that has it.
  defp queries do
    for library <- loaded(),
        {name, module} <- offered(library),
        name not in @not_offered,
        reduce: %{},
        do: (queries -> put_in(queries, [Access.key(to_string(name), %{}), library], module))
  end

  defp offered(library),
    do: Map.merge(library.queries(), Map.get(@with_extensions, library, %{}))

  @impl true
  def render(assigns) do
    {offered, asked} = offered_repos(assigns)
    assigns = assign(assigns, offered: offered, asked: asked)

    ~H"""
    <div>
      <.page
        :let={stats}
        id={@id}
        title="DB stats"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@stats}
      >
        <:meta :let={stats}>
          <span :if={stats.repo}>{stats.repo}</span>
          <span :if={sources(stats.rows) != ""}>{sources(stats.rows)}</span>
          <span :if={Page.max_rows(@runtime_opts) < stats.total}>
            {Page.max_rows(@runtime_opts)} of {format_number(stats.total)} rows
          </span>
        </:meta>
        <:controls>
          <form :if={@offered != []} id={"#{@id}-repo"} phx-change="select_repo" phx-target={@myself}>
            <label>
              Repo
              <select name="repo">
                <option :for={repo <- @offered} value={repo} selected={repo == @asked}>{repo}</option>
              </select>
            </label>
          </form>
          <form :if={@names != []} id={"#{@id}-query"} phx-change="select_query" phx-target={@myself}>
            <label>
              Query
              <select name="query">
                <option :for={name <- @names} value={name} selected={name == @query}>{name}</option>
              </select>
            </label>
          </form>
        </:controls>
        <p :if={stats.rows == [] and @names == []}>{how_to_add()}</p>
        <p :if={@names != [] and stats.repo == nil and stats.notes != []}>
          Check that the application runs there, and that its supervision tree starts the repo
          under its module's name.
          <span :if={@runtime_opts[:repo]}>
            The host offers only the repos in <code>:repo</code>, so check those names too.
          </span>
        </p>
        <p :if={stats.rows == [] and stats.errors == [] and stats.notes == []}>
          {@query} has no rows.
        </p>
        <.rows
          :if={stats.rows != []}
          stats={stats.rows}
          modules={@queries[@query]}
          shown={Page.max_rows(@runtime_opts)}
          sort={@sort}
          node?={@selected == "all"}
          myself={@myself}
        />
        <p :if={@runtime_opts[:sql_text] != true} class="mute">
          SQL text is hidden unless the host enables it.
        </p>
      </.page>
    </div>
    """
  end

  defp rows(assigns) do
    %{stats: rows, modules: modules, sort: sort, node?: node?, shown: shown} = assigns
    sorted = sorted(rows, modules, sort, node?)
    assigns = assigns |> assign(sorted) |> assign(rows: Enum.take(sorted.rows, shown))

    ~H"""
    <p :if={@sort == nil and match?([_, _ | _], @stats)} class="mute">
      In the order the database returned them.
    </p>
    <div class="scroll">
      <table>
        <thead>
          <tr>
            <.sort_headers rows={@stats} sort={@sort} columns={@headers} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td :if={@node?}>{row.node}</td>
            <td
              :for={{column, type} <- @columns}
              class={[number?(type) && "num", (sql?(column) or long?(row[column])) && "wrap"]}
            >
              <%= if sql?(column) do %>
                <code :if={row[column]} class="sql">{row[:highlighted][column] || row[column]}</code>
              <% else %>
                <.cell text={format(row[column], type)} type={type} />
              <% end %>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp sorted(rows, modules, sort, node?) do
    infos = infos(rows, modules)
    columns = columns(rows, infos)
    titles = for {column, type} <- columns, do: {column, title(column), number?(type) && "num"}
    headers = if node?, do: [{"node", "Node", nil} | titles], else: titles
    sort = shown_sort(sort, headers, order(rows, columns, infos))
    rows = sort_rows(rows, sort, &value(&1, sort))
    %{columns: columns, headers: headers, sort: sort, rows: rows}
  end

  # The library says which column a query is ordered by. Not always so: some queries have
  # no order, a database can sort text in its own way, and each node's rows are together.
  defp order(rows, columns, infos) do
    with [{name, direction} | _] <- Enum.find_value(infos, & &1[:order_by]),
         {column, _type} <- Enum.find(columns, &(String.downcase(elem(&1, 0)) == "#{name}")),
         sort = {column, direction},
         ^rows <- sort_rows(rows, sort, &value(&1, sort)) do
      sort
    else
      _no_order -> nil
    end
  end

  defp value(row, {"node", _direction}), do: row.node

  defp value(row, {column, _direction}) do
    case row[column] do
      "" <> text -> if column =~ ~r/version$/i, do: numbers_apart(text), else: amount(text)
      value -> value
    end
  end

  @seconds %{
    "month" => 2_592_000,
    "mo" => 2_592_000,
    "a" => 31_536_000,
    "wk" => 604_800,
    "day" => 86_400,
    "d" => 86_400,
    "h" => 3_600,
    "min" => 60,
    "second" => 1,
    "s" => 1
  }
  @units Map.merge(@seconds, %{
           "" => 1,
           "%" => 1,
           "byte" => 1,
           "kB" => 1_024,
           "MB" => 1_024 ** 2,
           "GB" => 1_024 ** 3,
           "TB" => 1_024 ** 4,
           "PB" => 1_024 ** 5
         })

  # Each number of a text with its unit. An interval has several: "2 days, 30 seconds".
  @parts ~r/\G\s*([-+]?)(\d[\d,]*(?:\.\d+)?|\.\d+)\s*([a-zA-Z%]*),?\s*/

  # What PostgreSQL gives as text can be an amount: an interval, or what pg_size_pretty and
  # to_char return. Any other text stays as it is, and is after them.
  defp amount(text) do
    parts = Regex.scan(@parts, text)
    whole? = parts |> Enum.map(&hd/1) |> IO.iodata_length() == byte_size(text)
    units = for [_part, _sign, _number, unit] <- parts, do: singular(unit)

    if whole? and known?(units),
      do: parts |> Enum.zip_with(units, &(number(&1) * @units[&2])) |> Enum.sum(),
      else: text
  end

  defp known?([]), do: false
  defp known?([unit]), do: is_map_key(@units, unit)
  defp known?(units), do: Enum.all?(units, &is_map_key(@seconds, &1))

  defp singular(unit) when unit in ~w[months days seconds bytes],
    do: String.trim_trailing(unit, "s")

  defp singular(unit), do: unit

  defp number([_part, sign, digits, _unit]) do
    {number, ""} = Float.parse("0" <> String.replace(digits, ",", ""))
    if sign == "-", do: -number, else: number
  end

  defp sources(rows),
    do: Enum.map_join(libraries(rows), ", ", fn {_library, _adapter, source} -> source end)

  # The libraries that the rows come from. The runtime goes by the adapter of
  # the repo too. Without one that only another node has.
  defp libraries(rows) do
    adapters =
      for repo <- rows |> Enum.map(& &1.repo) |> Enum.uniq(),
          module = Module.concat([repo]),
          Code.ensure_loaded?(module),
          function_exported?(module, :__adapter__, 0),
          do: module.__adapter__()

    Enum.filter(@libraries, fn {_library, adapter, _source} -> adapter in adapters end)
  end

  # What the rows' library says of their query. When that isn't known, any loaded here that
  # has the query says.
  defp infos(rows, modules) do
    modules = modules || %{}
    known = for {library, _adapter, _source} <- libraries(rows), do: library

    for module <- Map.values(if known == [], do: modules, else: Map.take(modules, known)),
        Code.ensure_loaded?(module),
        do: module.info()
  end

  # The columns the rows have, which leave out those with SQL, in the library's
  # order and with its type for each. The rows' other keys aren't the
  # database's, and are atoms.
  defp columns(rows, infos) do
    types =
      for info <- infos, %{name: name, type: type} <- info.columns, do: {to_string(name), type}

    rows
    |> Enum.flat_map(&Map.keys/1)
    |> Enum.uniq()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(fn column ->
      name = String.downcase(column)
      place = Enum.find_index(types, &match?({^name, _type}, &1)) || length(types)
      {place, column, type(name, List.keyfind(types, name, 0), Enum.map(rows, & &1[column]))}
    end)
    |> Enum.sort()
    |> Enum.map(fn {_place, column, type} -> {column, type} end)
  end

  # A process's or thread's number isn't an amount. The library can name a
  # column differently than its query does, which leaves the values to tell.
  defp type("thread", _type, _values), do: :id

  defp type(name, {name, type}, _values),
    do: if(String.ends_with?(name, "id"), do: :id, else: type)

  defp type(_name, nil, values),
    do: if(Enum.all?(values, &(is_number(&1) or is_nil(&1))), do: :numeric, else: :string)

  defp cell(%{type: :bytes, text: "" <> _} = assigns), do: ~H"<.quantity text={@text} />"
  defp cell(assigns), do: ~H"{@text}"

  defp title(column), do: column |> String.replace("_", " ") |> String.capitalize()

  defp number?(type), do: type in [:bytes, :id, :int, :integer, :numeric, :percent]

  defp long?(value), do: is_binary(value) and String.length(value) > 40

  defp format(nil, _type), do: nil
  defp format(value, _type) when is_boolean(value), do: if(value, do: "yes", else: "no")
  defp format(value, :id) when is_integer(value), do: value

  defp format(value, type) when type in [:bytes, :numeric, :percent] do
    case parse(value) do
      {number, ""} -> format_amount(number, type)
      _text -> value
    end
  end

  defp format(value, _type) when is_integer(value), do: format_number(value)
  defp format(value, _type) when is_binary(value) or is_number(value), do: value
  defp format(value, _type), do: inspect(value)

  # The runtime returns a Decimal as text.
  defp parse(value) when is_number(value), do: {value, ""}
  defp parse(value) when is_binary(value), do: Float.parse(value)
  defp parse(_value), do: :error

  defp format_amount(number, :bytes), do: number |> round() |> format_bytes()
  defp format_amount(number, :percent), do: "#{Float.round(number * 100.0, 1)}%"
  defp format_amount(number, :numeric) when is_integer(number), do: format_number(number)
  defp format_amount(number, :numeric), do: Float.round(number, 4)
end
