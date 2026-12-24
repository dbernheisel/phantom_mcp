defmodule Phantom.Dashboard.Live do
  @moduledoc false
  use Phoenix.LiveView

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Assets
  alias Phantom.Dashboard.CallLatency
  alias Phantom.Dashboard.Calls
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
  alias Phantom.Dashboard.Supervisors
  alias Phantom.Dashboard.System
  alias Phantom.Dashboard.Telemetry
  alias Phantom.Dashboard.Trace

  # In the sidebar's order, a group's pages together. `component` is the
  # LiveComponent that shows the page.
  @pages [
    %{path: "calls", title: "Calls", group: "MCP", component: Calls},
    %{path: "overview", title: "Overview", group: "Node", component: Overview},
    %{path: "system", title: "System", group: "Node", component: System},
    %{path: "os", title: "OS", group: "Node", component: OS},
    %{path: "processes", title: "Processes", group: "Processes", component: Processes},
    %{path: "supervisors", title: "Supervisors", group: "Processes", component: Supervisors},
    %{path: "ets", title: "ETS", group: "Processes", component: ETS},
    %{path: "ports", title: "Ports", group: "Processes", component: Ports},
    %{path: "errors", title: "Errors", group: "Activity", component: Errors},
    %{path: "telemetry", title: "Telemetry", group: "Activity", component: Telemetry},
    %{path: "call-latency", title: "Call latency", group: "Activity", component: CallLatency},
    %{path: "metrics", title: "Metrics", group: "Activity", component: Metrics},
    %{path: "trace", title: "Trace", group: "Activity", component: Trace},
    %{path: "phoenix", title: "Phoenix", group: "Libraries", component: Phoenix},
    %{path: "db-pool", title: "DB pool", group: "Libraries", component: DBPool},
    %{path: "db-stats", title: "DB stats", group: "Libraries", component: DBStats},
    %{path: "oban", title: "Oban", group: "Libraries", component: Oban}
  ]

  # The pages that need something an application may not have or name. Phoenix
  # isn't one: the dashboard itself runs on it.
  @optional [OS, Metrics, DBPool, DBStats, Oban]

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       pages: own_pages(session["runtime_opts"]) ++ hosted_pages(session),
       runtime_opts: session["runtime_opts"],
       base_path: session["base_path"],
       live_socket_path: session["live_socket_path"],
       csp_nonces: session["csp_nonces"]
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    page = find_page(params["runtime_dashboard_page"])
    kept = kept_in(uri)

    {:noreply,
     assign(socket,
       page: page,
       page_title: page.title,
       node: kept["node"],
       process: kept["process"]
     )}
  end

  @impl true
  def handle_event("runtime_open_page", %{"page" => "pages/" <> _ = path}, socket) do
    page = Enum.find(socket.assigns.pages, &(&1.path == path))
    to = page_path(socket.assigns.base_path, page, socket.assigns.node)
    {:noreply, redirect(socket, to: to)}
  end

  def handle_event("runtime_open_page", %{"page" => path}, socket),
    do: {:noreply, open(socket, find_page(path), socket.assigns.node)}

  def handle_event("select_node", %{"node" => node}, socket),
    do: {:noreply, open(socket, socket.assigns.page, node, socket.assigns.process)}

  def handle_event("open_process", %{"process" => process, "node" => node}, socket),
    do: {:noreply, open(socket, socket.assigns.page, node, process)}

  def handle_event("close_process", _params, socket),
    do: {:noreply, open(socket, socket.assigns.page, socket.assigns.node)}

  defp open(socket, page, node, process \\ nil),
    do: push_patch(socket, to: page_path(socket.assigns.base_path, page, node, process))

  @impl true
  def render(assigns) do
    ~H"""
    <div class="dashboard">
      <.sidebar pages={@pages} current={@page.path} base_path={@base_path} node={@node} />
      <main>
        <.live_component
          module={@page.component}
          id={@page.path}
          runtime_opts={@runtime_opts}
          map_script={Assets.pele_path(@base_path)}
          tasks_path={path_of("tasks", assigns)}
          {Page.kept_by_parent(@node, @process)}
        />
      </main>
    </div>
    """
  end

  # From the query alone: in the params, a host's scope can have a `:node` too.
  defp kept_in(uri), do: URI.decode_query(URI.parse(uri).query || "")

  defp hosted_pages(%{"additional_pages" => pages, "runtime_opts" => runtime_opts}) do
    case HostedPages.menu(pages, node(), runtime_opts) do
      {:ok, menu} -> menu
      {:error, _reason} -> []
    end
  end

  @doc false
  def own_pages(runtime_opts), do: Enum.map(@pages, &check_available(&1, runtime_opts))

  defp check_available(%{component: component} = page, runtime_opts)
       when component in @optional do
    if available?(component, runtime_opts),
      do: page,
      else: Map.put(page, :unavailable, component.how_to_add())
  end

  defp check_available(page, _runtime_opts), do: page

  defp available?(Metrics, runtime_opts), do: Metrics.available?(runtime_opts)
  defp available?(component, _runtime_opts), do: component.available?()

  # Nil for a page the dashboard doesn't have.
  defp path_of(path, %{pages: pages, base_path: base_path, node: node}) do
    page = Enum.find(pages, &(&1.path == path))
    page && page_path(base_path, page, node)
  end

  defp find_page(nil), do: find_page("overview")

  defp find_page(path),
    do: Enum.find(@pages, &(&1.path == path)) || raise(PageNotFound, page: path)
end
