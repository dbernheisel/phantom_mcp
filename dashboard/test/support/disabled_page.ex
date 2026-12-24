defmodule Phantom.DashboardTest.DisabledPage do
  # A LiveDashboard page that says it can't be shown, or nothing at all. It has
  # none of the optional callbacks, and updates itself.
  use Phoenix.LiveDashboard.PageBuilder, refresher?: false

  @impl true
  def menu_link(link, _capabilities), do: link

  @impl true
  def render(assigns), do: ~H|<p id="plain">Plain</p>|
end
