defmodule Phantom.Dashboard.Live do
  @moduledoc false
  use Phoenix.LiveView

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Overview
  alias Phantom.Dashboard.PageNotFound

  # In the sidebar's order, a group's pages together. `component` is the
  # LiveComponent that shows the page.
  @pages [%{path: "overview", title: "Overview", group: "Node", component: Overview}]

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       pages: @pages,
       base_path: session["base_path"],
       live_socket_path: session["live_socket_path"],
       csp_nonces: session["csp_nonces"]
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = page(params["runtime_dashboard_page"])
    {:noreply, assign(socket, page: page, page_title: page.title)}
  end

  @impl true
  def handle_event("open_page", %{"page" => path}, socket),
    do: {:noreply, push_patch(socket, to: "#{socket.assigns.base_path}/#{path}")}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="dashboard">
      <.sidebar pages={@pages} current={@page.path} base_path={@base_path} />
      <main>
        <.live_component module={@page.component} id={@page.path} />
      </main>
    </div>
    """
  end

  defp page(nil), do: hd(@pages)
  defp page(path), do: Enum.find(@pages, &(&1.path == path)) || raise(PageNotFound, page: path)
end
