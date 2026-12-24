defmodule Phantom.DashboardTest.PageLive do
  # An application's own LiveView with one of the dashboard's pages in it, for
  # live_isolated/3: the session's `page` is the page's module.
  use Phoenix.LiveView

  def mount(_params, session, socket) do
    runtime_opts = Map.get(session, "runtime_opts", max_window_ms: 20)

    {:ok,
     assign(socket,
       page: session["page"],
       runtime_opts: runtime_opts,
       tasks_path: session["tasks_path"]
     )}
  end

  def handle_info({:runtime_opts, runtime_opts}, socket),
    do: {:noreply, assign(socket, runtime_opts: runtime_opts)}

  def render(assigns) do
    ~H"""
    <h1>Admin</h1>
    <.live_component module={@page} id="page" runtime_opts={@runtime_opts} tasks_path={@tasks_path} />
    """
  end
end
