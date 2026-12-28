defmodule Phantom.Dashboard.Supervisors do
  @moduledoc """
  The dashboard's Supervisors page: one application's supervision tree on each
  node, with the processes linked to its workers that no supervisor started. A
  tab for each node says how many of its children run and restart. In the
  dashboard, each of them leads to its process.

  It opens on the application your endpoint belongs to.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Supervisors} id="supervisors" />

  To draw the tree as a map too, give it `map_script`, as the
  [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
  shows. Give it `runtime_opts` to read with options of
  `Phantom.Tools.Runtime`, such as `runtime_opts={[max_rows: 5_000]}` to list
  more than 1,000 children on each node.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components
  import Phantom.Dashboard.Flowchart, only: [flowchart: 1]

  alias Phantom.Dashboard.Flowchart
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.SupervisorTree
  alias Phantom.Tools.Runtime

  # The runtime's own caps, 100 rows and 50 KB, suit a model's context. An idle
  # web server alone has more children, which would hide the application's.
  @caps [max_rows: 1_000, max_bytes: 500_000]

  @columns [{"name", "Process", nil}, {"kind", "Kind", nil}, {"children", "Children", "num"}]

  @impl true
  def mount(socket) do
    app = Application.get_application(socket.endpoint) || :phantom_mcp_dashboard
    app = to_string(app)

    {:ok,
     assign(socket, application: app, view: "table", map_script: nil, base_path: nil, sort: nil)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("select_application", %{"application" => application}, socket),
    do: {:noreply, socket |> assign(application: application) |> read_trees(keep: false)}

  def handle_event("show", %{"view" => view}, socket) when view in ~w[table map],
    do: {:noreply, assign(socket, view: view)}

  def handle_event("sort", %{"by" => by}, socket) when by in ~w[name kind children],
    do: {:noreply, assign(socket, sort: toggle_sort(socket.assigns.sort, by))}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  # Another node's tab shows what was read of it until it's read again.
  defp read(socket) do
    socket
    |> Page.read(:applications, &applications/2, %{}, keep: true)
    |> read_trees(keep: true)
  end

  defp read_trees(socket, keep),
    do: Page.read(socket, :trees, &trees/2, %{"application" => socket.assigns.application}, keep)

  # Those with a process, on any node: most that are loaded have none.
  defp applications(%{"nodes" => [picked]}, opts) do
    results =
      picked
      |> Page.every_node()
      |> Page.read_each(&Runtime.processes/2, %{"group_by" => "application"}, opts)

    names =
      for {_node, result} <- results, %{key: name} <- result.rows, name != "(none)", do: name

    {:ok, %{names: names |> Enum.uniq() |> Enum.sort()}}
  end

  defp trees(%{"application" => application, "nodes" => [picked]}, opts) do
    nodes = Page.every_node(picked)
    opts = Keyword.merge(@caps, opts)
    results = Page.read_each(nodes, &Runtime.supervisors/2, %{"application" => application}, opts)

    trees =
      for {node, %{errors: []} = result} <- results, into: %{} do
        {:ok, %{notes: notes}} = Page.without_count_note({:ok, result})
        tree = SupervisorTree.build(result.rows, result.total)
        {node, %{tree: tree, read: length(result.rows), total: result.total, notes: notes}}
      end

    {:ok,
     %{
       nodes: nodes,
       trees: trees,
       asked: length(nodes),
       notes: [],
       errors: Enum.flat_map(results, fn {_node, result} -> result.errors end)
     }}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={result}
        id={@id}
        title="Supervisors"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        picker={false}
        myself={@myself}
        result={@trees}
      >
        <:controls>
          <.view_picker :if={@map_script} view={@view} myself={@myself} />
          <form
            id={"#{@id}-application"}
            phx-change="select_application"
            phx-target={@myself}
          >
            <label>
              Application
              <select name="application">
                <option
                  :for={name <- names(@applications, @application)}
                  value={name}
                  selected={name == @application}
                >
                  {name}
                </option>
              </select>
            </label>
          </form>
        </:controls>
        <div class="tabs" role="group" aria-label="Node">
          <button
            :for={node <- result.nodes}
            type="button"
            aria-pressed={to_string(node == shown(result, @selected))}
            phx-click="select_node"
            phx-value-node={node}
            phx-target={@picker_target}
          >
            <code>{node}</code>
            <span class={health_class(result.trees[node])}>{health(result.trees[node])}</span>
          </button>
        </div>
        <.tree
          :if={result.trees[shown(result, @selected)]}
          id={@id}
          read={result.trees[shown(result, @selected)]}
          node={shown(result, @selected)}
          application={@application}
          script={@view == "map" && @map_script}
          sort={@sort}
          base_path={@base_path}
          myself={@myself}
        />
      </.page>
    </div>
    """
  end

  defp tree(%{read: %{tree: nil}} = assigns) do
    ~H"""
    <p>{@application} has no supervisor on {@node}.</p>
    """
  end

  defp tree(%{script: script} = assigns) when script in [nil, false] do
    %{read: %{tree: tree}, sort: sort} = assigns
    assigns = assign(assigns, columns: @columns, siblings: SupervisorTree.most_siblings(tree))
    assigns = assign(assigns, :rows, tree |> SupervisorTree.sort(sort) |> SupervisorTree.rows())

    ~H"""
    <.cut read={@read} />
    <p :if={@sort == nil and match?([_, _ | _], @siblings)} class="mute">
      The children are in their supervisor's own order.
    </p>
    <div class="scroll">
      <table>
        <thead>
          <tr>
            <.sort_headers rows={@siblings} sort={@sort} columns={@columns} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="wrap">
              <span :for={_level <- 1..row.level//1} class="indent"></span>
              <span :if={row.error} class="bad">Couldn't list the children: {row.error}</span>
              <.member_link
                :if={!row.error}
                member={member(row, row.name, @node)}
                base_path={@base_path}
              />
              {" "}<code :if={row.module not in [nil, row.name]} class="mute">{row.module}</code>
            </td>
            <td>
              {kind(row.kind)}
              <span :if={SupervisorTree.restarting?(row)} class="warn">restarting</span>
              <span :if={row.status == "undefined"} class="mute">not running</span>
            </td>
            <td class="num">{row.children}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp tree(assigns) do
    %{read: read, node: node, base_path: base_path} = assigns
    {boxes, edges, total} = SupervisorTree.map(read.tree)

    boxes =
      for box <- boxes,
          do: Map.put(box, :href, box |> member(hd(box.lines), node) |> member_path(base_path))

    assigns = assign(assigns, boxes: boxes, edges: edges, total: total)

    ~H"""
    <.cut read={@read} />
    <p :if={length(@boxes) < @total} class="mute">
      The map has the {length(@boxes)} boxes nearest the top, of {@total}. The table has every child.
    </p>
    <.flowchart
      id={"#{@id}-map"}
      source={Flowchart.source(@boxes, @edges)}
      label={"The supervision tree of #{@application} on #{@node}: #{health(@read)}"}
      script={@script}
      links={@base_path != nil}
    />
    <p class="mute">Solid arrow: supervises. Dashed line: linked, not supervised.</p>
    """
  end

  defp member(%{ref: ref}, label, node),
    do: %{label: label, open: ref && {:process, ref}, node: node}

  defp cut(assigns) do
    ~H"""
    <ul :if={@read.notes != []} class="notes">
      <li :for={note <- @read.notes}>{note}</li>
    </ul>
    <p :if={@read.read < @read.total} class="mute">
      The first {format_number(@read.read)} of {format_number(@read.total)} children were read.
    </p>
    """
  end

  defp names(%{ok?: true, result: %{names: names}}, picked),
    do: [picked | names] |> Enum.uniq() |> Enum.sort()

  defp names(_unread, picked), do: [picked]

  # The first tab, this node's, stands for all of them.
  defp shown(result, picked), do: if(picked in result.nodes, do: picked, else: hd(result.nodes))

  defp health(nil), do: "Didn't answer"
  defp health(%{tree: nil}), do: "Not running here"

  defp health(%{tree: tree, read: read, total: total}) do
    %{running: running, restarting: restarting} = SupervisorTree.health(tree)
    running = "#{format_number(running)} running"
    health = if restarting > 0, do: "#{restarting} restarting, #{running}", else: running

    if read < total,
      do: "#{format_number(read)} of #{format_number(total)} read: #{health}",
      else: health
  end

  defp health_class(%{tree: tree}) when tree != nil,
    do: if(SupervisorTree.health(tree).restarting > 0, do: "warn")

  defp health_class(_no_tree), do: nil

  defp kind("linked"), do: "linked, not supervised"
  defp kind(kind), do: kind
end
