defmodule Phantom.Dashboard.ETS do
  @moduledoc """
  The dashboard's ETS page: a node's largest ETS tables, with who owns them,
  and any one of them in detail, with the processes around it. It never shows
  what's in them.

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

  @default_sort {"memory", :desc}

  @impl true
  def mount(socket), do: {:ok, assign(socket, table: nil, base_path: nil, sort: @default_sort)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("open_table", %{"table" => table, "node" => node}, socket),
    do: {:noreply, Page.update(%{table: table, selected: node}, socket, &read/1)}

  def handle_event("close_table", _params, socket),
    do: {:noreply, Page.update(%{table: nil}, socket, &read/1)}

  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name node owner type size memory],
      do: {:noreply, socket |> assign(sort: toggle_sort(socket.assigns.sort, by)) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{table: nil}} = socket),
    do: Page.read_sorted(socket, :tables, &read_tables/2, @default_sort)

  defp read(%{assigns: %{table: table}} = socket),
    do: Page.read(socket, :detail, &ETSReader.on_each_node/2, %{"table" => table})

  defp read_tables(args, opts) do
    with {:ok, result} <- args |> Runtime.ets(opts) |> Page.without_count_note(),
         do: {:ok, %{result | rows: ProcessReader.put_owner_names(result.rows, opts)}}
  end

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
      title="ETS"
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@tables}
    >
      <:meta :let={tables}>
        <span :if={tables.rows != []}>{top(tables, "table", "tables")}, {first(tables.sort)}</span>
      </:meta>
      <div :if={tables.rows != []} class="scroll">
        <table>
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

  defp first({"memory", :asc}), do: "least memory first"
  defp first({"memory", :desc}), do: "most memory first"
  defp first({"size", :asc}), do: "fewest rows first"
  defp first({"size", :desc}), do: "most rows first"
  defp first({text, :asc}), do: "#{text}s from A to Z"
  defp first({text, :desc}), do: "#{text}s from Z to A"
end
