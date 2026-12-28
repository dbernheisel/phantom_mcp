defmodule Phantom.Dashboard.ETS do
  @moduledoc """
  The dashboard's Tables page: a node's largest ETS, DETS and Mnesia tables, with
  who owns the ETS ones, and any one of those in detail, with the processes around
  it. It never shows what's in a table, and never starts Mnesia.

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

  @default_sort {"bytes", :desc}
  @kinds %{"ets" => "ETS", "dets" => "DETS", "mnesia" => "Mnesia"}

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
      when by in ~w[name node kind owner type size bytes],
      do: {:noreply, socket |> assign(sort: toggle_sort(socket.assigns.sort, by)) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{table: nil}} = socket),
    do: Page.read_sorted(socket, :tables, &read_tables/2, @default_sort)

  defp read(%{assigns: %{table: table}} = socket),
    do: Page.read(socket, :detail, &ETSReader.on_each_node/2, %{"table" => table})

  defp read_tables(args, opts) do
    with {:ok, result} <-
           args |> Map.put("kind", "all") |> Runtime.ets(opts) |> Page.without_count_note(),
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
      title="Tables"
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@tables}
      notes_below
    >
      <:meta :let={tables}>
        <span :if={tables.rows != []}>{top(tables, "table", "tables")}, {first(tables.sort)}</span>
      </:meta>
      <div :if={tables.rows != []} class="scroll">
        <.list {assigns} tables={tables} copies?={Enum.any?(tables.rows, & &1[:copies])} />
      </div>
    </.page>
    """
  end

  defp list(assigns) do
    ~H"""
    <table>
      <thead>
        <tr>
          <.sort_header by="name" sort={@tables.sort} myself={@myself}>Table</.sort_header>
          <.sort_header :if={@selected == "all"} by="node" sort={@tables.sort} myself={@myself}>
            Node
          </.sort_header>
          <.sort_header by="kind" sort={@tables.sort} myself={@myself}>Kind</.sort_header>
          <.sort_header by="owner" sort={@tables.sort} myself={@myself}>Owner</.sort_header>
          <.sort_header by="type" sort={@tables.sort} myself={@myself}>Type</.sort_header>
          <.sort_header by="size" sort={@tables.sort} myself={@myself} class="num">
            Objects
          </.sort_header>
          <.sort_header by="bytes" sort={@tables.sort} myself={@myself} class="num">
            Size
          </.sort_header>
          <th :if={@copies?} class="after-num">Nodes with a copy</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={table <- @tables.rows}>
          <td class="wrap">
            <.table_name table={table} ref={opened_by(table)} picker_target={@picker_target} />
          </td>
          <td :if={@selected == "all"}>{table.node}</td>
          <td>
            {kind(table.kind)}
            <small :if={table[:storage]}>{ETSReader.storage(table.storage)}</small>
          </td>
          <td class="wrap"><code :if={table[:owner_name]}>{table.owner_name}</code></td>
          <td>{table.type}</td>
          <%= if table[:error] do %>
            <td colspan="2" class="num bad">{String.capitalize(table.error)}</td>
          <% else %>
            <td class="num">{format_number(table.size)}</td>
            <td class="num">
              <.quantity :if={table.bytes} text={format_bytes(table.bytes)} />
              <small :if={on_disk?(table)}>on disk</small>
            </td>
          <% end %>
          <td :if={@copies?} class="wrap after-num">{Enum.join(table[:copies] || [], ", ")}</td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp table_name(%{ref: nil} = assigns), do: ~H"<code>{@table.name}</code>"

  defp table_name(assigns) do
    ~H"""
    <button
      type="button"
      class="link"
      phx-click="open_table"
      phx-value-table={@ref}
      phx-value-node={@table.node}
      phx-target={@picker_target}
    >
      <code>{@table.name}</code>
    </button>
    """
  end

  # Mnesia's tables in memory are ETS tables too, of the same name.
  defp opened_by(%{kind: "ets"} = table), do: ETSReader.ref(table)

  defp opened_by(%{storage: storage, error: nil, name: name})
       when storage in ~w[ram_copies disc_copies],
       do: name

  defp opened_by(_table), do: nil

  defp kind(kind), do: @kinds[kind]

  defp on_disk?(table), do: table.kind == "dets" or table[:storage] == "disc_only_copies"

  defp first({"bytes", :asc}), do: "smallest first"
  defp first({"bytes", :desc}), do: "largest first"
  defp first({"size", :asc}), do: "fewest objects first"
  defp first({"size", :desc}), do: "most objects first"
  defp first({text, :asc}), do: "#{text}s from A to Z"
  defp first({text, :desc}), do: "#{text}s from Z to A"
end
