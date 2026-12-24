defmodule Phantom.Dashboard.ETS do
  @moduledoc """
  The dashboard's ETS page: a node's largest ETS tables, with who owns them,
  and never what's in them.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.ETS} id="ets" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_rows: 500]}` to list more than 100.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Tools.Runtime

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :tables, &read_tables/2)

  defp read_tables(args, opts) do
    with {:ok, result} <- args |> Runtime.ets(opts) |> Page.without_count_note(),
         do: {:ok, %{result | rows: ProcessReader.put_owner_names(result.rows, opts)}}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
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
          <span :if={tables.rows != []}>{top(tables, "table", "tables")}, most memory first</span>
        </:meta>
        <div :if={tables.rows != []} class="scroll">
          <table>
            <thead>
              <tr>
                <th>Table</th>
                <th :if={@selected == "all"}>Node</th>
                <th>Owner</th>
                <th>Type</th>
                <th class="num">Size</th>
                <th class="num">Memory</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={table <- tables.rows}>
                <td class="wrap"><code>{table.name}</code></td>
                <td :if={@selected == "all"}>{table.node}</td>
                <td class="wrap"><code>{table.owner_name}</code></td>
                <td>{table.type}</td>
                <td class="num">{format_number(table.size)}</td>
                <td class="num">{format_bytes(table.memory)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end
end
