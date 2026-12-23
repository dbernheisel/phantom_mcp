defmodule Phantom.DashboardTest.PrefixedEndpoint do
  # Behind a proxy that serves it under /app, which its `url: [path: "/app"]` says.
  use Phoenix.Endpoint, otp_app: :phantom_mcp_dashboard

  @session [store: :cookie, key: "_dashboard_test", signing_salt: "dashboard"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]]

  plug Plug.Session, @session
  plug Phantom.DashboardTest.Router
end
