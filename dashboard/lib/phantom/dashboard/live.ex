defmodule Phantom.Dashboard.Live do
  @moduledoc false
  # Without its debug logs: a session's ID, which Session trace's form is sent with, lets
  # whoever has it act as that client.
  use Phoenix.LiveView, log: false

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.A2A
  alias Phantom.Dashboard.Assets
  alias Phantom.Dashboard.AuthFailures
  alias Phantom.Dashboard.Broadway
  alias Phantom.Dashboard.CallLatency
  alias Phantom.Dashboard.Calls
  alias Phantom.Dashboard.Clients
  alias Phantom.Dashboard.DBPool
  alias Phantom.Dashboard.DBStats
  alias Phantom.Dashboard.Errors
  alias Phantom.Dashboard.ETS
  alias Phantom.Dashboard.HostedPages
  alias Phantom.Dashboard.Metrics
  alias Phantom.Dashboard.Oban
  alias Phantom.Dashboard.OS
  alias Phantom.Dashboard.Overview
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.PageNotFound
  alias Phantom.Dashboard.Phoenix
  alias Phantom.Dashboard.Ports
  alias Phantom.Dashboard.Processes
  alias Phantom.Dashboard.Registry
  alias Phantom.Dashboard.SessionTrace
  alias Phantom.Dashboard.Supervisors
  alias Phantom.Dashboard.System
  alias Phantom.Dashboard.Tasks
  alias Phantom.Dashboard.Trace
  alias Phantom.Dashboard.WorthALook

  # In the sidebar's order, a group's pages together. `component` is the
  # LiveComponent that shows the page, and `opens_on` the node it shows until
  # one is picked, when that isn't the one that serves it.
  @pages [
    %{
      path: "worth-a-look",
      title: "Worth a look",
      group: nil,
      component: WorthALook,
      opens_on: "all"
    },
    %{path: "calls", title: "Calls", group: "MCP", component: Calls},
    %{path: "clients", title: "Clients", group: "MCP", component: Clients},
    %{path: "registry", title: "Registry", group: "MCP", component: Registry},
    %{path: "tasks", title: "Tasks", group: "MCP", component: Tasks, opens_on: "all"},
    %{path: "a2a", title: "A2A", group: "MCP", component: A2A},
    %{
      path: "auth-failures",
      title: "Auth failures",
      group: "MCP",
      component: AuthFailures,
      unavailable_title: "Auth failures is off"
    },
    %{
      path: "session-trace",
      title: "Session trace",
      group: "MCP",
      component: SessionTrace,
      opens_on: "all"
    },
    %{path: "overview", title: "Overview", group: "Node", component: Overview},
    %{path: "system", title: "System", group: "Node", component: System},
    %{path: "os", title: "OS", group: "Node", component: OS},
    %{path: "processes", title: "Processes", group: "Processes", component: Processes},
    %{path: "supervisors", title: "Supervisors", group: "Processes", component: Supervisors},
    %{path: "ets", title: "Tables", group: "Processes", component: ETS},
    %{path: "ports", title: "Ports", group: "Processes", component: Ports},
    %{path: "errors", title: "Errors", group: "Activity", component: Errors},
    %{
      path: "call-latency",
      title: "Call latency",
      group: "Activity",
      component: CallLatency,
      unavailable_title: "Call latency is off"
    },
    %{path: "metrics", title: "Metrics", group: "Activity", component: Metrics},
    %{
      path: "trace",
      title: "Trace",
      group: "Activity",
      component: Trace,
      unavailable_title: "Trace is off"
    },
    %{path: "phoenix", title: "Phoenix", group: "Libraries", component: Phoenix},
    %{path: "db-pool", title: "DB pool", group: "Libraries", component: DBPool},
    %{path: "db-stats", title: "DB stats", group: "Libraries", component: DBStats},
    %{path: "oban", title: "Oban", group: "Libraries", component: Oban},
    %{path: "broadway", title: "Broadway", group: "Libraries", component: Broadway}
  ]

  # The pages that need something an application may not have, name or turn on. Phoenix
  # isn't one: the dashboard itself runs on it.
  @optional [AuthFailures, OS, CallLatency, Metrics, Trace, DBPool, DBStats, Oban, Broadway]

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       pages: own_pages(session) ++ hosted_pages(session),
       findings: nil,
       find: nil,
       linked: nil,
       process_order: {"message_queue_len", :desc},
       runtime_opts: session["runtime_opts"],
       tracing: session["tracing"] == true,
       base_path: session["base_path"],
       live_socket_path: session["live_socket_path"],
       csp_nonces: session["csp_nonces"]
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    page = find_page(params["runtime_dashboard_page"])
    kept = kept_in(uri)
    linked = SessionTrace.linked(kept)

    {:noreply,
     assign(socket,
       page: page,
       page_title: page.title,
       node: kept["node"],
       process: kept["process"],
       live_view: kept["live_view"],
       name: Processes.name(kept),
       port: kept["port"],
       table: kept["table"],
       find: found(linked, socket.assigns),
       linked: linked
     )}
  end

  # What was sent by the page's form isn't in the address, so only another link replaces it.
  defp found(linked, %{find: find, linked: linked}), do: find
  defp found(linked, _another), do: SessionTrace.find(linked)

  @impl true
  def handle_event("runtime_open_page", %{"page" => path}, socket) do
    %{pages: pages, base_path: base_path, node: node} = socket.assigns

    case Enum.find(pages, &(&1.path == path)) do
      nil -> {:noreply, socket}
      %{hosted: _} = page -> {:noreply, redirect(socket, to: page_path(base_path, page, node))}
      page -> {:noreply, open(socket, page, node)}
    end
  end

  def handle_event("select_node", %{"node" => node}, socket) do
    %{page: page, process: process, linked: linked} = socket.assigns
    {:noreply, open(socket, page, node, process, linked || listed(socket.assigns))}
  end

  def handle_event("find_processes", params, socket) do
    %{page: page, node: node} = assigns = socket.assigns
    {:noreply, open(socket, page, node, nil, listed(%{assigns | name: Processes.name(params)}))}
  end

  def handle_event("find_calls", params, socket) do
    %{page: page, node: node, find: find} = socket.assigns
    find = SessionTrace.sent(params, find)
    {:noreply, socket |> assign(find: find, linked: nil) |> open(page, node)}
  end

  def handle_event("open_process", %{"process" => process, "node" => node}, socket),
    do: {:noreply, open(socket, socket.assigns.page, node, process)}

  def handle_event("close_process", _params, socket),
    do: {:noreply, open(socket, socket.assigns.page, socket.assigns.node)}

  def handle_event("open_port", %{"port" => port, "node" => node}, socket),
    do: {:noreply, open(socket, socket.assigns.page, node, nil, {:port, port})}

  def handle_event("close_port", _params, socket),
    do: {:noreply, open(socket, socket.assigns.page, socket.assigns.node)}

  def handle_event("open_table", %{"table" => table, "node" => node}, socket),
    do: {:noreply, open(socket, socket.assigns.page, node, nil, {:table, table})}

  def handle_event("close_table", _params, socket),
    do: {:noreply, open(socket, socket.assigns.page, socket.assigns.node)}

  defp open(socket, page, node, process \\ nil, linked \\ nil),
    do: push_patch(socket, to: page_path(socket.assigns.base_path, page, node, process, linked))

  # Which processes Processes lists.
  defp listed(%{live_view: live_view, name: name}), do: [live_view: live_view, name: name]

  # From Worth a look, for the sidebar. A read that was started again can end last.
  @impl true
  def handle_info({:runtime_findings, number, count}, socket) do
    case socket.assigns.findings do
      {newer, _count} when newer > number -> {:noreply, socket}
      _older_or_none -> {:noreply, assign(socket, findings: {number, count})}
    end
  end

  # From Processes, which is gone while another page is open.
  def handle_info({:runtime_process_order, sort}, socket),
    do: {:noreply, assign(socket, process_order: sort)}

  # A message for a hook that the host attached, which passes it on.
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="dashboard">
      <.sidebar
        pages={@pages}
        current={@page.path}
        base_path={@base_path}
        node={@node}
        counts={counts(@findings)}
      />
      <main>
        <.live_component
          module={@page.component}
          id={@page.path}
          runtime_opts={@runtime_opts}
          tracing={@tracing}
          map_script={Assets.pele_path(@base_path)}
          tasks_path={path_of("tasks", assigns)}
          trace_path={path_of("session-trace", assigns)}
          find={@find}
          live_view={@live_view}
          name={@name}
          port={@port}
          table={@table}
          base_path={@base_path}
          count_to={self()}
          kept_order={@process_order}
          {kept(@page, @node, @process)}
        />
      </main>
    </div>
    """
  end

  defp kept(%{opens_on: opens_on}, node, process),
    do: Page.kept_by_parent(node, process, opens_on)

  defp kept(_page, node, process), do: Page.kept_by_parent(node, process)

  defp counts({_number, count}) when count > 0, do: %{"worth-a-look" => count}
  defp counts(_none_or_unread), do: %{}

  # From the query alone: in the params, a host's scope can have a `:node` too.
  defp kept_in(uri), do: URI.decode_query(URI.parse(uri).query || "")

  defp hosted_pages(%{"additional_pages" => pages, "runtime_opts" => runtime_opts}) do
    case HostedPages.menu(pages, node(), runtime_opts) do
      {:ok, menu} -> menu
      {:error, _reason} -> []
    end
  end

  @doc false
  def own_pages(session), do: Enum.map(@pages, &check_available(&1, session))

  defp check_available(%{component: component} = page, session)
       when component in @optional do
    if available?(component, session),
      do: page,
      else: Map.put(page, :unavailable, component.how_to_add())
  end

  defp check_available(page, _session), do: page

  defp available?(Metrics, session), do: Metrics.available?(session["runtime_opts"])

  defp available?(component, session) when component in [CallLatency, Trace],
    do: session["tracing"] == true

  defp available?(component, _session), do: component.available?()

  # Nil for a page the dashboard doesn't have.
  defp path_of(path, %{pages: pages, base_path: base_path, node: node}) do
    page = Enum.find(pages, &(&1.path == path))
    page && page_path(base_path, page, node)
  end

  defp find_page(nil), do: hd(@pages)

  defp find_page(path),
    do: Enum.find(@pages, &(&1.path == path)) || raise(PageNotFound, page: path)
end
