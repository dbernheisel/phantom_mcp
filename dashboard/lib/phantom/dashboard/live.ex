defmodule Phantom.Dashboard.Live do
  @moduledoc false
  use Phoenix.LiveView

  alias Phantom.Dashboard.Overview
  alias Phantom.Dashboard.PageNotFound

  # The sidebar's pages, in order: path, title and LiveComponent.
  @pages [{"overview", "Overview", Overview}]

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
    {page, title, component} = page(params["page"])
    {:noreply, assign(socket, page: page, page_title: title, component: component)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="dashboard">
      <nav aria-label="Runtime pages">
        <b>Runtime Dashboard</b>
        <.link
          :for={{page, title, _component} <- @pages}
          patch={"#{@base_path}/#{page}"}
          aria-current={page == @page && "page"}
        >
          {title}
        </.link>
      </nav>
      <main>
        <.live_component module={@component} id={@page} />
      </main>
    </div>
    """
  end

  defp page(nil), do: hd(@pages)
  defp page(page), do: List.keyfind(@pages, page, 0) || raise(PageNotFound, page: page)
end
