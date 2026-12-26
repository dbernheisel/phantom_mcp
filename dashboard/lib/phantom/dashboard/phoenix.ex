defmodule Phantom.Dashboard.Phoenix do
  @moduledoc """
  The dashboard's Phoenix page: a node's channels and LiveViews, with how many
  processes run each, and its endpoints. It never reads a LiveView's state. In
  the dashboard, a LiveView's name links to its processes.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Phoenix} id="phoenix" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_rows: 500]}` to list more than 100 of each.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @impl true
  def mount(socket), do: {:ok, assign(socket, base_path: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :running, &read_running/2)

  # All at once, so that a node that doesn't answer costs one timeout. The
  # runtime reads the state of some LiveViews to size their assigns, which this
  # page doesn't show.
  defp read_running(args, opts) do
    opts = Keyword.put(opts, :max_assigns, 0)

    [endpoints | running] =
      ~w[endpoints channels live_views]
      |> Task.async_stream(&Runtime.phoenix(Map.put(args, "show", &1), opts),
        max_concurrency: 3,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} ->
        {:ok, result} = Page.without_count_note(result)
        result
      end)

    results = [endpoints | running]
    rows = running |> Enum.flat_map(& &1.rows) |> Enum.sort_by(& &1.count, :desc)

    {:ok,
     %{
       rows: rows,
       total: Enum.sum_by(running, & &1.total),
       endpoints: endpoints.rows |> Enum.map(& &1.endpoint) |> Enum.uniq() |> Enum.sort(),
       notes: results |> Enum.flat_map(& &1.notes) |> Enum.uniq(),
       errors: results |> Enum.flat_map(& &1.errors) |> Enum.uniq()
     }}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={running}
        id={@id}
        title="Phoenix"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@running}
      >
        <:meta :let={running}>
          <span :if={running.endpoints != []}>{endpoints(running.endpoints)}</span>
          <span :if={length(running.rows) < running.total}>
            {length(running.rows)} of {format_number(running.total)} channels and LiveViews
          </span>
        </:meta>
        <p :if={running.rows == [] and running.errors == [] and running.notes == []}>
          No channels or LiveViews are running.
        </p>
        <div :if={running.rows != []} class="scroll">
          <table>
            <thead>
              <tr>
                <th>Channel / LiveView</th>
                <th :if={@selected == "all"}>Node</th>
                <th class="num">Topics</th>
                <th class="num">Processes</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- running.rows}>
                <td class="wrap"><.name row={row} base_path={@base_path} /></td>
                <td :if={@selected == "all"}>{row.node}</td>
                <td class="num">{row[:topics] && format_number(row.topics)}</td>
                <td class="num">{format_number(row.count)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end

  # Without the dashboard around it, the page has nowhere to link to.
  defp name(%{base_path: "" <> _, row: %{view: _, count: count}} = assigns) when count > 0 do
    ~H"""
    <.link patch={
      page_path(@base_path, %{path: "processes"}, @row.node, nil, {:live_view, @row.view})
    }>
      <code>{@row.view}</code>
    </.link>
    """
  end

  defp name(assigns), do: ~H"<code>{@row[:module] || @row.view}</code>"

  defp endpoints([endpoint]), do: "endpoint #{endpoint}"
  defp endpoints(endpoints), do: "endpoints #{Enum.join(endpoints, ", ")}"
end
