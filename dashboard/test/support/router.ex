defmodule Phantom.DashboardTest.Router do
  use Phoenix.Router, helpers: false

  import Phantom.Dashboard.Router
  import Phoenix.Controller
  import Phoenix.LiveView.Router
  import Plug.Conn

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
  end

  pipeline :staff_only do
    plug :require_staff
  end

  scope "/", host: "runtime." do
    pipe_through :browser

    runtime_dashboard "/", live_session_name: :root_runtime_dashboard
  end

  scope "/" do
    pipe_through :browser

    runtime_dashboard "/runtime"
    live "/admin", Phantom.DashboardTest.HostLive
  end

  scope "/orgs/:org" do
    pipe_through :browser

    runtime_dashboard "/runtime",
      live_session_name: :org_runtime_dashboard,
      live_socket_path: "/other/live"
  end

  scope "/staff" do
    pipe_through [:browser, :staff_only]

    runtime_dashboard "/runtime",
      live_session_name: :staff_runtime_dashboard,
      on_mount: Phantom.DashboardTest.StaffAuth
  end

  defp require_staff(conn, _opts) do
    if get_session(conn, "staff"),
      do: conn,
      else: conn |> send_resp(403, "Staff only") |> halt()
  end
end
