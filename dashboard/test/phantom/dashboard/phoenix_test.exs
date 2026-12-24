defmodule Phantom.Dashboard.PhoenixTest do
  # Not async: starts a node, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest, only: [socket: 1, subscribe_and_join: 3]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.RoomChannel
  alias Phantom.DashboardTest.UserSocket

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  test "lists channels and LiveViews with how many processes run each" do
    for topic <- ~w[room:1 room:2 room:2],
        do: {:ok, _, _} = subscribe_and_join(socket(UserSocket), RoomChannel, topic)

    view = open("/runtime/phoenix")
    assert has_element?(view, "header .meta", "endpoints Phantom.DashboardTest.Endpoint")
    assert has_element?(view, "header .meta", "Phantom.DashboardTest.PrefixedEndpoint")
    assert has_element?(view, "tbody tr", ~r/DashboardTest.RoomChannel\s+2\s+3/)
    assert has_element?(view, "tbody tr", ~r/Phantom.Dashboard.Live\s+1/)
  end

  test "never reads the state of a LiveView" do
    view = open("/runtime/phoenix")
    :erlang.trace(view.pid, true, [:receive])
    view |> element("#phoenix button", "Refresh") |> render_click()
    render_async(view, @timeout)
    refute_received {:trace, _pid, :receive, {:system, _from, :get_state}}
  end

  test "names each one's node while it shows all of them" do
    {peer, other} = Peer.start(:dashboard_phoenix)
    on_exit(fn -> Peer.stop(peer, other) end)
    refute has_element?(open("/runtime/phoenix"), "th", "Node")

    view = open("/runtime/phoenix?node=all")
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", ~r/Phantom.Dashboard.Live\s+#{node()}\s+\d/)

    # It has this one's code, and runs none of it.
    view = open("/runtime/phoenix?node=#{other}")
    assert has_element?(view, "p", "No channels or LiveViews are running.")
    refute has_element?(view, "table")
  end

  test "says which node didn't answer once, though it reads three things of it" do
    view = open("/runtime/phoenix?node=gone@127.0.0.1")

    assert ["gone@127.0.0.1: not connected"] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[role=alert]")
             |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    refute has_element?(view, "p", "No channels")
  end
end
