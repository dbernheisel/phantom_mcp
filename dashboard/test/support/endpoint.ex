defmodule Phantom.DashboardTest.Endpoint do
  use Phoenix.Endpoint, otp_app: :phantom_mcp_dashboard

  @session [store: :cookie, key: "_dashboard_test", signing_salt: "dashboard"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]]

  plug Plug.Session, @session
  plug Phantom.DashboardTest.Router
end
