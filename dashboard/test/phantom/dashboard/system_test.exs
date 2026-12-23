defmodule Phantom.Dashboard.SystemTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.PageLive

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(runtime_opts) do
    session = %{"page" => Phantom.Dashboard.System, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  test "lists every loaded application, and the versions" do
    view = open([])

    assert has_element?(view, "header", "#{length(Application.loaded_applications())} app")
    assert has_element?(view, "tr:has(td:first-child code)", "phoenix_live_view")
    assert has_element?(view, "tr td", to_string(Application.spec(:phoenix, :vsn)))
    assert has_element?(view, "dd", to_string(:erlang.system_info(:system_architecture)))
    assert has_element?(view, "dd", "#{System.otp_release()} / #{System.version()}")
  end

  test "shows only the environment variables named in :env_keys" do
    view = open([])
    assert has_element?(view, "dd", "none named in :env_keys")
    refute render(view) =~ System.fetch_env!("PATH")

    view = open(env_keys: ["HOME", "DASHBOARD_UNSET"])
    assert has_element?(view, "dd", "HOME=#{System.fetch_env!("HOME")}")
    assert has_element?(view, "dd", "DASHBOARD_UNSET isn't set")
  end

  test "the dashboard's router names them for the page" do
    {:ok, view, _html} = live(build_conn(), "/runtime/system")
    render_async(view, @timeout)
    assert has_element?(view, "#system dd", "DASHBOARD_TEST isn't set")
  end
end
