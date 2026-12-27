defmodule Phantom.Dashboard.OverviewTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Overview
  alias Phantom.DashboardTest.PageLive

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp terms(view) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("dt") |> texts()
  end

  defp texts(elements), do: Enum.map(elements, &(&1 |> LazyHTML.text() |> String.trim()))

  setup do
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => Overview})
    render_async(view, @timeout)
    %{view: view}
  end

  test "shows a node's uptime, memory, counts, I/O, run queues and memory change", %{view: view} do
    assert terms(view) == [
             "Uptime",
             "Total memory",
             "Processes",
             "ETS",
             "Binary",
             "Atoms",
             "Process count",
             "Port count",
             "Atom count",
             "ETS table count",
             "Total I/O in / out",
             "Run queue, CPU",
             "Run queue, I/O",
             "Memory change over 20 ms"
           ]

    [change] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("dd:last-of-type")
      |> texts()

    assert change =~ ~r/^([+-][\d.]+ [KM]?B|0 B)$/
  end

  test "names the versions the node runs", %{view: view} do
    assert has_element?(
             view,
             "header",
             "OTP #{System.otp_release()}, Elixir #{System.version()}"
           )
  end

  test "shows the allocators on request", %{view: view} do
    refute has_element?(view, "table")

    view |> element("#page-allocators") |> render_change(%{"allocators" => "true"})
    render_async(view, @timeout)
    assert has_element?(view, "#page-allocators input[type=checkbox][checked]")
    assert has_element?(view, "td", "eheap_alloc")

    view |> element("#page-allocators") |> render_change(%{"allocators" => "false"})
    render_async(view, @timeout)
    refute has_element?(view, "table")
  end

  test "leaves out the memory change when the host allows no window" do
    session = %{"page" => Overview, "runtime_opts" => [max_window_ms: 0]}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)

    assert has_element?(view, "dt", "Total memory")
    refute has_element?(view, "dt", "Memory change")
  end

  test "names no versions when no node answers", %{view: view} do
    assert has_element?(view, "header .meta span:first-child", "OTP")

    view |> element("#page-nodes") |> render_change(%{"node" => "gone@127.0.0.1"})
    render_async(view, @timeout)
    assert has_element?(view, "header .meta span:first-child", "read at")
  end
end
