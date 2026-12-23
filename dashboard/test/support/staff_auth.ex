defmodule Phantom.DashboardTest.StaffAuth do
  # Checks the session again when the websocket connects.
  import Phoenix.LiveView

  def on_mount(:default, _params, %{"staff" => "until_connected"}, socket) do
    if connected?(socket), do: {:halt, redirect(socket, to: "/login")}, else: {:cont, socket}
  end

  def on_mount(:default, _params, _session, socket), do: {:cont, socket}
end
