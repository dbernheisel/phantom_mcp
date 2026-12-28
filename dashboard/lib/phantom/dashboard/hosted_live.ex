defmodule Phantom.Dashboard.HostedLive do
  @moduledoc false
  # Shows one of the application's LiveDashboard pages beside the dashboard's
  # own. It does for the page what LiveDashboard's PageLive does, except that it
  # refreshes only when asked.
  #
  # The page shares this LiveView's assigns, so all but the ones that PageBuilder
  # promises it are in `runtime_dashboard`.
  use Phoenix.LiveView

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.HostedPages
  alias Phantom.Dashboard.HostedRouter
  alias Phantom.Dashboard.Live
  alias Phantom.Dashboard.PageNotFound
  alias Phoenix.LiveDashboard.PageBuilder

  @compile {:no_warn_undefined, [PageBuilder]}

  @impl true
  def mount(params, session, socket) do
    path = params["runtime_dashboard_page"]
    page = Enum.find(session["additional_pages"], &(to_string(&1.path) == path))
    if page == nil, do: raise(PageNotFound, page: path)

    asked = asked_node(params)
    params = page_params(params)
    picked = asked || to_string(node())
    connected = [node() | Node.list()]
    node = Enum.find(connected, &(to_string(&1) == picked))
    {menu, problem} = menu(node, picked, session)
    entry = Enum.find(menu, &(&1.hosted == page.path))
    title = if entry, do: entry.title, else: path

    dashboard = %{
      pages: Live.own_pages(session["runtime_opts"]) ++ menu,
      base_path: session["base_path"],
      live_socket_path: session["live_socket_path"],
      nodes: connected |> Enum.map(&to_string/1) |> Kernel.++([picked]) |> Enum.uniq(),
      node: asked,
      picked: picked,
      current: "pages/#{path}",
      title: title,
      problem: problem || unavailable(entry, title, picked)
    }

    socket =
      assign(socket,
        runtime_dashboard: dashboard,
        page_title: title,
        csp_nonces: session["csp_nonces"],
        page:
          struct!(PageBuilder,
            module: page.module,
            route: page.path,
            node: node,
            params: params,
            info: params["info"],
            allow_destructive_actions: session["allow_destructive_actions"]
          )
      )

    if dashboard.problem,
      do: {:ok, socket},
      else:
        socket
        |> HostedRouter.put(prefix(socket, dashboard.base_path))
        |> apply_page(:mount, [params, page.session], &{:ok, &1})
  end

  # Without the node's own answer, the sidebar has the pages as they are here.
  defp menu(nil, picked, session), do: {menu_here(session), "#{picked}: not connected"}

  defp menu(node, _picked, session) do
    case HostedPages.menu(session["additional_pages"], node, session["runtime_opts"]) do
      {:ok, menu} -> {menu, nil}
      {:error, problem} -> {menu_here(session), problem}
    end
  end

  defp menu_here(session) do
    case HostedPages.menu(session["additional_pages"], node(), session["runtime_opts"]) do
      {:ok, menu} -> menu
      {:error, _problem} -> []
    end
  end

  defp unavailable(entry, title, picked) when entry == nil or is_map_key(entry, :unavailable),
    do: "#{title} says it can't be shown on #{picked}."

  defp unavailable(_entry, _title, _picked), do: nil

  defp asked_node(%{"runtime_dashboard_node" => "" <> _ = node}), do: node
  defp asked_node(_params), do: nil

  # As LiveDashboard names them. The router's own names keep clear of the host's,
  # and a query can give one a value that isn't text.
  defp page_params(params) do
    {own, params} = Map.split(params, ["runtime_dashboard_page", "runtime_dashboard_node"])

    for {"runtime_dashboard_" <> name, "" <> _ = value} <- own, into: params, do: {name, value}
  end

  # PageBuilder adds the endpoint's own path itself.
  defp prefix(socket, base_path) do
    endpoint_path = socket.endpoint.path("/") |> String.trim_trailing("/")
    String.replace_prefix(base_path, endpoint_path, "") <> "/pages"
  end

  @impl true
  def handle_params(params, uri, %{assigns: %{runtime_dashboard: %{problem: nil}}} = socket) do
    params = page_params(params)

    socket
    |> update(:page, &%{&1 | params: params, info: params["info"]})
    |> apply_page(:handle_params, [params, uri], &{:noreply, &1})
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("runtime_open_page", %{"page" => path}, socket) do
    dashboard = socket.assigns.runtime_dashboard

    case Enum.find(dashboard.pages, &(&1.path == path)) do
      nil ->
        {:noreply, socket}

      page ->
        {:noreply, redirect(socket, to: page_path(dashboard.base_path, page, dashboard.node))}
    end
  end

  def handle_event("runtime_select_node", %{"node" => "" <> _ = node}, socket) do
    %{runtime_dashboard: dashboard, page: page} = socket.assigns
    to = page_path(dashboard.base_path, %{hosted: page.route}, node)
    {:noreply, redirect(socket, to: to)}
  end

  def handle_event("runtime_select_node", _params, socket), do: {:noreply, socket}

  # The page never mounted, so none of the rest is for it.
  def handle_event(
        _event,
        _params,
        %{assigns: %{runtime_dashboard: %{problem: "" <> _}}} = socket
      ),
      do: {:noreply, socket}

  def handle_event("runtime_refresh", _params, socket) do
    socket
    |> update(:page, &%{&1 | tick: &1.tick + 1})
    |> apply_page(:handle_refresh, [], &{:noreply, &1})
  end

  def handle_event("show_info", %{"info" => info}, socket) do
    to = PageBuilder.live_dashboard_path(socket, socket.assigns.page, info: info)
    {:noreply, push_patch(socket, to: to)}
  end

  def handle_event(event, params, socket),
    do: socket.assigns.page.module.handle_event(event, params, socket)

  @impl true
  def handle_info(_message, %{assigns: %{runtime_dashboard: %{problem: "" <> _}}} = socket),
    do: {:noreply, socket}

  def handle_info(message, socket),
    do: apply_page(socket, :handle_info, [message], &{:noreply, &1})

  # PageBuilder's callbacks are optional, except render/1.
  defp apply_page(socket, callback, args, default) do
    module = socket.assigns.page.module

    if function_exported?(module, callback, length(args) + 1),
      do: apply(module, callback, args ++ [socket]),
      else: default.(socket)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="dashboard">
      <.sidebar
        pages={@runtime_dashboard.pages}
        current={@runtime_dashboard.current}
        base_path={@runtime_dashboard.base_path}
        node={@runtime_dashboard.node}
        hosted
      />
      <main>
        <div class="page">
          <header>
            <h1>{@runtime_dashboard.title}</h1>
            <p class="meta">A LiveDashboard page</p>
            <.node_picker
              id="hosted-nodes"
              nodes={@runtime_dashboard.nodes}
              selected={@runtime_dashboard.picked}
              event="runtime_select_node"
            />
            <button
              :if={refreshes?(@runtime_dashboard, @page)}
              type="button"
              phx-click="runtime_refresh"
            >
              Refresh
            </button>
          </header>
          <p :if={@runtime_dashboard.problem} role="alert">{@runtime_dashboard.problem}</p>
        </div>
        <div :if={!@runtime_dashboard.problem} class="hosted">
          <PageBuilder.live_modal
            :if={info_component(@page.info)}
            id="modal"
            title={@page.info}
            return_to={info_path(@socket, @page).(@page.node, [])}
          >
            <.live_component
              id={@page.info}
              module={info_component(@page.info)}
              path={info_path(@socket, @page)}
              return_to={info_path(@socket, @page).(@page.node, [])}
              page={@page}
            />
          </PageBuilder.live_modal>
          {@page.module.render(assigns)}
        </div>
      </main>
    </div>
    """
  end

  # A page can say that it has nothing to refresh, or does so on its own.
  defp refreshes?(dashboard, page),
    do: dashboard.problem == nil and page.module.__page_live__(:refresher?)

  defp info_path(socket, page) do
    params = Map.delete(page.params, "info")
    &PageBuilder.live_dashboard_path(socket, page.route, &1, params, Enum.into(&2, params))
  end

  defp info_component("PID<" <> _), do: Phoenix.LiveDashboard.ProcessInfoComponent
  defp info_component("Port<" <> _), do: Phoenix.LiveDashboard.PortInfoComponent
  defp info_component("Socket<" <> _), do: Phoenix.LiveDashboard.SocketInfoComponent
  defp info_component("ETS<" <> _), do: Phoenix.LiveDashboard.EtsInfoComponent
  defp info_component("App<" <> _), do: Phoenix.LiveDashboard.AppInfoComponent
  defp info_component(_other), do: nil
end
