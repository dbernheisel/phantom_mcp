defmodule Phantom.DashboardTest.HostLive do
  # An application's own LiveView with one of the dashboard's pages in it.
  use Phoenix.LiveView

  def render(assigns) do
    ~H"""
    <h1>Admin</h1>
    <.live_component module={Phantom.Dashboard.Overview} id="memory" />
    """
  end
end
