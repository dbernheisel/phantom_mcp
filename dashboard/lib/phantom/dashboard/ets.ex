defmodule Phantom.Dashboard.ETS do
  @moduledoc """
  The dashboard's Tables page: a node's largest ETS tables, with who owns them,
  and any one of them in detail, with the processes around it. It also lists the
  node's DETS and Mnesia tables. It never shows what's in a table, and never
  starts Mnesia.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.ETS} id="ets" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_rows: 500]}` to list more than 100.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.ETSDetail
  alias Phantom.Dashboard.ETSReader
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Tools.Runtime

  @default_sorts %{
    "ets" => {"memory", :desc},
    "dets" => {"file_size", :desc},
    "mnesia" => {"memory", :desc}
  }

  @impl true
  def mount(socket) do
    {:ok, assign(socket, table: nil, base_path: nil, table_kind: "ets", sorts: @default_sorts)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("open_table", %{"table" => table, "node" => node}, socket),
    do: {:noreply, Page.update(%{table: table, selected: node}, socket, &read/1)}

  def handle_event("close_table", _params, socket),
    do: {:noreply, Page.update(%{table: nil}, socket, &read/1)}

  def handle_event("show_kind", %{"kind" => kind}, socket) when is_map_key(@default_sorts, kind),
    do: {:noreply, Page.update(%{table_kind: kind}, socket, &read/1)}

  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name node owner type size memory file_size],
      do: {:noreply, socket |> Page.toggle_sort(socket.assigns.table_kind, by) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{table: nil, table_kind: kind, sorts: sorts}} = socket) do
    socket
    |> assign(sort: sorts[kind])
    |> Page.read_sorted(:tables, &read_tables(kind, &1, &2), @default_sorts[kind])
  end

  defp read(%{assigns: %{table: table}} = socket),
    do: Page.read(socket, :detail, &ETSReader.on_each_node/2, %{"table" => table})

  defp read_tables("ets", args, opts) do
    with {:ok, result} <- args |> Runtime.ets(opts) |> Page.without_count_note(),
         do: {:ok, %{result | rows: ProcessReader.put_owner_names(result.rows, opts)}}
  end

  defp read_tables(kind, args, opts),
    do: args |> Map.put("kind", kind) |> Runtime.ets(opts) |> Page.without_count_note()

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.one_table :if={@table} {assigns} />
      <.tables :if={!@table} {assigns} />
    </div>
    """
  end

  defp one_table(assigns) do
    ~H"""
    <.page
      :let={result}
      id={@id}
      title={@table}
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      picker={false}
      myself={@myself}
      result={@detail}
    >
      <:controls>
        <button type="button" phx-click="close_table" phx-target={@picker_target}>All tables</button>
      </:controls>
      <ETSDetail.ets_detail table={@table} result={result} base_path={@base_path} />
    </.page>
    """
  end

  defp tables(assigns) do
    ~H"""
    <.page
      :let={tables}
      id={@id}
      title="Tables"
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@tables}
    >
      <:meta :let={tables}>
        <span :if={tables.rows != []}>{summary(tables, @table_kind)}</span>
      </:meta>
      <:controls>
        <.kinds picked={@table_kind} myself={@myself} />
      </:controls>
      <p :if={@table_kind == "dets" and tables.rows == [] and tables.errors == []}>
        No DETS tables are open.
      </p>
      <div :if={tables.rows != []} class="scroll">
        <.dets :if={@table_kind == "dets"} {assigns} tables={tables} />
        <.mnesia :if={@table_kind == "mnesia"} {assigns} tables={tables} />
        <table :if={@table_kind == "ets"}>
          <thead>
            <tr>
              <.sort_header by="name" sort={tables.sort} myself={@myself}>Table</.sort_header>
              <.sort_header :if={@selected == "all"} by="node" sort={tables.sort} myself={@myself}>
                Node
              </.sort_header>
              <.sort_header by="owner" sort={tables.sort} myself={@myself}>Owner</.sort_header>
              <.sort_header by="type" sort={tables.sort} myself={@myself}>Type</.sort_header>
              <.sort_header by="size" sort={tables.sort} myself={@myself} class="num">
                Size
              </.sort_header>
              <.sort_header by="memory" sort={tables.sort} myself={@myself} class="num">
                Memory
              </.sort_header>
            </tr>
          </thead>
          <tbody>
            <tr :for={table <- tables.rows}>
              <td class="wrap">
                <button
                  type="button"
                  class="link"
                  phx-click="open_table"
                  phx-value-table={ETSReader.ref(table)}
                  phx-value-node={table.node}
                  phx-target={@picker_target}
                >
                  <code>{table.name}</code>
                </button>
                <.mnesia_mark table={table} />
              </td>
              <td :if={@selected == "all"}>{table.node}</td>
              <td class="wrap"><code>{table.owner_name}</code></td>
              <td>{table.type}</td>
              <td class="num">{format_number(table.size)}</td>
              <td class="num"><.quantity text={format_bytes(table.memory)} /></td>
            </tr>
          </tbody>
        </table>
      </div>
    </.page>
    """
  end

  defp kinds(assigns) do
    ~H"""
    <span class="seg" role="group" aria-label="Kind of table">
      <button
        :for={{kind, title} <- [{"ets", "ETS"}, {"dets", "DETS"}, {"mnesia", "Mnesia"}]}
        type="button"
        aria-pressed={to_string(kind == @picked)}
        phx-click="show_kind"
        phx-value-kind={kind}
        phx-target={@myself}
      >
        {title}
      </button>
    </span>
    """
  end

  defp dets(assigns) do
    ~H"""
    <table>
      <thead>
        <tr>
          <.sort_header by="name" sort={@tables.sort} myself={@myself}>Table</.sort_header>
          <.sort_header :if={@selected == "all"} by="node" sort={@tables.sort} myself={@myself}>
            Node
          </.sort_header>
          <.sort_header by="type" sort={@tables.sort} myself={@myself}>Type</.sort_header>
          <.sort_header by="size" sort={@tables.sort} myself={@myself} class="num">
            Objects
          </.sort_header>
          <.sort_header by="file_size" sort={@tables.sort} myself={@myself} class="num">
            File size
          </.sort_header>
        </tr>
      </thead>
      <tbody>
        <tr :for={table <- @tables.rows}>
          <td class="wrap"><code>{table.name}</code><.mnesia_mark table={table} /></td>
          <td :if={@selected == "all"}>{table.node}</td>
          <td>{table.type}</td>
          <.unread_table :if={table.error} error={table.error} />
          <td :if={!table.error} class="num">{format_number(table.size)}</td>
          <td :if={!table.error} class="num">
            <.quantity text={format_bytes(table.file_size)} />
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp mnesia(assigns) do
    ~H"""
    <table>
      <thead>
        <tr>
          <.sort_header by="name" sort={@tables.sort} myself={@myself}>Table</.sort_header>
          <.sort_header :if={@selected == "all"} by="node" sort={@tables.sort} myself={@myself}>
            Node
          </.sort_header>
          <th>Storage</th>
          <.sort_header by="size" sort={@tables.sort} myself={@myself} class="num">
            Objects
          </.sort_header>
          <.sort_header by="memory" sort={@tables.sort} myself={@myself} class="num">
            Memory
          </.sort_header>
          <th class="after-num">Nodes with a copy</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={table <- @tables.rows}>
          <td class="wrap"><code>{table.name}</code></td>
          <td :if={@selected == "all"}>{table.node}</td>
          <td>{ETSReader.storage(table.storage)}</td>
          <.unread_table :if={table.error} error={table.error} />
          <td :if={!table.error} class="num">{format_number(table.size)}</td>
          <td :if={!table.error} class="num">
            <.quantity :if={table.memory} text={format_bytes(table.memory)} />
            <small :if={table.storage == "disc_only_copies"}>on disk</small>
          </td>
          <td class="wrap after-num">{Enum.join(table.copies, ", ")}</td>
        </tr>
      </tbody>
    </table>
    """
  end

  # A node on 0.10.0-rc.1 doesn't say which are Mnesia's.
  defp mnesia_mark(assigns) do
    ~H"""
    <small :if={@table[:mnesia_storage]}>Mnesia table</small>
    """
  end

  defp unread_table(assigns) do
    ~H"""
    <td colspan="2" class="num bad">{String.capitalize(@error)}</td>
    """
  end

  defp summary(tables, kind),
    do: "#{top(tables, "table", "tables")}, #{first(tables.sort, kind)}"

  defp first({"memory", :asc}, _kind), do: "least memory first"
  defp first({"memory", :desc}, _kind), do: "most memory first"
  defp first({"file_size", :asc}, _kind), do: "smallest file first"
  defp first({"file_size", :desc}, _kind), do: "largest file first"
  defp first({"size", :asc}, kind), do: "fewest #{entries(kind)} first"
  defp first({"size", :desc}, kind), do: "most #{entries(kind)} first"
  defp first({text, :asc}, _kind), do: "#{text}s from A to Z"
  defp first({text, :desc}, _kind), do: "#{text}s from Z to A"

  defp entries("ets"), do: "rows"
  defp entries(_kind), do: "objects"
end
