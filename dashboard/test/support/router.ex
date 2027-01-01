defmodule Phantom.DashboardTest.Router do
  use Phoenix.Router, helpers: false

  import Phantom.Dashboard.Router
  import Phoenix.Controller
  import Phoenix.LiveDashboard.Router
  import Plug.Conn

  # LiveViewTest waits for what a page still measures when its test ends.
  @quick [max_window_ms: 20]

  # As in LiveDashboard's own option.
  @additional_pages [
    sample: {Phantom.DashboardTest.HostedPage, title: "Sample"},
    plain: {Phantom.DashboardTest.DisabledPage, {:ok, "Plain"}},
    off: {Phantom.DashboardTest.DisabledPage, {:disabled, "Off"}},
    unset:
      {Phantom.DashboardTest.DisabledPage, {:disabled, "Unset", "https://example.com/setup"}},
    skipped: {Phantom.DashboardTest.DisabledPage, :skip},
    ets: Phoenix.LiveDashboard.EtsPage
  ]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
  end

  pipeline :csp_nonces do
    plug :put_nonces
  end

  pipeline :staff_only do
    plug :require_staff
  end

  scope "/", host: "runtime." do
    pipe_through :browser

    runtime_dashboard "/", live_session_name: :root_runtime_dashboard, runtime_opts: @quick
  end

  scope "/" do
    pipe_through :browser

    runtime_dashboard "/runtime",
      tracing: true,
      runtime_opts: [env_keys: ["DASHBOARD_TEST"]] ++ @quick

    # Long enough for this node to answer, for a test with one that never does.
    runtime_dashboard "/hurried",
      live_session_name: :hurried_runtime_dashboard,
      runtime_opts: [timeout: 1_000] ++ @quick

    live_dashboard "/dashboard"

    runtime_dashboard "/hosting",
      live_session_name: :hosting_runtime_dashboard,
      tracing: true,
      runtime_opts: [timeout: 1_000, metrics: Phantom.DashboardTest.Metrics] ++ @quick,
      additional_pages: @additional_pages
  end

  scope "/orgs/:org" do
    pipe_through :browser

    runtime_dashboard "/runtime",
      live_session_name: :org_runtime_dashboard,
      live_socket_path: "/other/live",
      runtime_opts: @quick

    runtime_dashboard "/hosting",
      live_session_name: :org_hosting_runtime_dashboard,
      allow_destructive_actions: true,
      additional_pages: @additional_pages
  end

  scope "/teams/:page/:hash" do
    pipe_through :browser

    runtime_dashboard "/runtime",
      live_session_name: :team_runtime_dashboard,
      runtime_opts: @quick
  end

  scope "/nonce" do
    pipe_through [:browser, :csp_nonces]

    runtime_dashboard "/one",
      live_session_name: :one_nonce_runtime_dashboard,
      csp_nonce_assign_key: :script_nonce

    runtime_dashboard "/each",
      live_session_name: :each_nonce_runtime_dashboard,
      csp_nonce_assign_key: %{style: :style_nonce, script: :script_nonce}

    runtime_dashboard "/hosting",
      live_session_name: :nonce_hosting_runtime_dashboard,
      csp_nonce_assign_key: %{style: :style_nonce, script: :script_nonce},
      on_mount: Phantom.DashboardTest.CustomHooks,
      additional_pages: @additional_pages
  end

  scope "/staff" do
    pipe_through [:browser, :staff_only]

    runtime_dashboard "/runtime",
      live_session_name: :staff_runtime_dashboard,
      on_mount: Phantom.DashboardTest.StaffAuth,
      additional_pages: @additional_pages,
      runtime_opts: @quick
  end

  defp put_nonces(conn, _opts),
    do: conn |> assign(:script_nonce, "for-script") |> assign(:style_nonce, "for-style")

  defp require_staff(conn, _opts) do
    if get_session(conn, "staff"),
      do: conn,
      else: conn |> send_resp(403, "Staff only") |> halt()
  end
end
