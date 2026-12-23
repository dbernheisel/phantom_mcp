defmodule Phantom.Dashboard.LiveTest do
  # Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp pick(view, node) do
    view |> element("#overview-nodes") |> render_change(%{"node" => node})
    render_async(view, @timeout)
  end

  defp options(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#overview-nodes option")
    |> LazyHTML.attribute("value")
  end

  test "is titled Runtime Dashboard and opens on the first page" do
    {:ok, view, html} = live(build_conn(), "/runtime")

    assert html |> LazyHTML.from_document() |> LazyHTML.query("title") |> LazyHTML.text() =~
             "Overview · Runtime Dashboard"

    assert has_element?(view, "nav b", "Runtime Dashboard")
    assert has_element?(view, "nav a[aria-current=page]", "Overview")
    assert has_element?(view, "h1", "Overview")
  end

  test "opens the page picked on a narrow screen" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    view |> element("#page-picker") |> render_change(%{"page" => "overview"})
    assert_patch(view, "/runtime/overview")
  end

  test "an unknown page is a 404" do
    assert_error_sent 404, fn -> get(build_conn(), "/runtime/nope") end
  end

  test "reads this node until another is picked" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    render_async(view, @timeout)

    assert has_element?(view, "#overview-nodes option[selected][value='#{node()}']", "this node")
    assert has_element?(view, "#overview section", to_string(node()))
    assert has_element?(view, "#overview dd", "MB")
  end

  test "picks one connected node, or all of them" do
    {peer, other} = Peer.start(:dashboard_other)
    on_exit(fn -> :peer.stop(peer) end)

    {:ok, view, _html} = live(build_conn(), "/runtime")
    render_async(view, @timeout)
    assert options(view) == [to_string(node()), to_string(other), "all"]

    pick(view, to_string(other))
    assert has_element?(view, "#overview-nodes option[selected][value='#{other}']")
    assert has_element?(view, "#overview section", to_string(other))
    refute has_element?(view, "#overview section", to_string(node()))

    pick(view, "all")
    assert has_element?(view, "#overview section", to_string(other))
    assert has_element?(view, "#overview section", to_string(node()))
  end

  test "says when the node picked isn't connected any more" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    pick(view, "gone@127.0.0.1")

    assert has_element?(view, "#overview [role=alert]", "gone@127.0.0.1: not connected")
    assert has_element?(view, "#overview-nodes option[selected][value='gone@127.0.0.1']")
    refute has_element?(view, "#overview section")
  end

  test "a page works alone in the host's own LiveView" do
    {:ok, view, _html} = live(build_conn(), "/admin")
    render_async(view, @timeout)

    refute has_element?(view, "nav")
    assert has_element?(view, "#memory-nodes option[selected][value='#{node()}']")
    assert has_element?(view, "#memory section", to_string(node()))
  end
end
