defmodule Phantom.Dashboard.PhoenixTest do
  # Not async: starts a node, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest, only: [socket: 1, subscribe_and_join: 3]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Overview
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.RoomChannel
  alias Phantom.DashboardTest.UserSocket
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp host_page(page) do
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => page})
    render_async(view, @timeout)
    view
  end

  defp follow(view, live_view) do
    view |> element("#phoenix tbody a", live_view) |> render_click()
    path = assert_patch(view)
    render_async(view, @timeout)
    path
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

  test "links a LiveView to its processes, on the node picked" do
    pids = for _process <- 1..2, do: host_page(Overview).pid
    view = open("/runtime/phoenix?node=#{node()}")
    path = follow(view, "Phantom.DashboardTest.PageLive")

    assert %URI{path: "/runtime/processes", query: query} = URI.parse(path)

    assert URI.decode_query(query) == %{
             "node" => to_string(node()),
             "live_view" => "Phantom.DashboardTest.PageLive"
           }

    assert has_element?(view, "#processes header .meta", "2 processes")
    for pid <- pids, do: assert(has_element?(view, "#processes tbody td", inspect(pid)))
    refute has_element?(view, "#processes tbody tr:nth-child(3)")
  end

  test "links to the row's own node while it shows all of them" do
    {peer, other} = Peer.start(:dashboard_phoenix_link)
    on_exit(fn -> Peer.stop(peer, other) end)
    %{pid: pid} = host_page(Overview)
    view = open("/runtime/phoenix?node=all")
    path = follow(view, "Phantom.DashboardTest.PageLive")

    assert URI.decode_query(URI.parse(path).query)["node"] == to_string(node())
    assert has_element?(view, "#processes-nodes option[selected][value='#{node()}']")
    assert has_element?(view, "#processes tbody td", inspect(pid))
  end

  test "has no link for a channel" do
    {:ok, _, _} = subscribe_and_join(socket(UserSocket), RoomChannel, "room:1")
    view = open("/runtime/phoenix")
    assert has_element?(view, "tbody td", "Phantom.DashboardTest.RoomChannel")
    refute has_element?(view, "tbody a", "Phantom.DashboardTest.RoomChannel")
  end

  test "has no link for a LiveView that no process runs" do
    rows =
      for {live_view, count} <- [{"MyAppWeb.BusyLive", 2}, {"MyAppWeb.IdleLive", 0}],
          do: %{node: to_string(node()), view: live_view, count: count}

    running = %{
      rows: rows,
      total: 2,
      endpoints: [],
      notes: [],
      errors: [],
      read_at: DateTime.utc_now(),
      took_ms: 1
    }

    html =
      rendered_to_string(
        Phantom.Dashboard.Phoenix.render(%{
          __changed__: nil,
          id: "phoenix",
          nodes: [to_string(node())],
          selected: to_string(node()),
          picker_target: nil,
          myself: nil,
          base_path: "/runtime",
          runtime_opts: [],
          sort: {"count", :desc},
          running: AsyncResult.ok(running)
        })
      )

    page = LazyHTML.from_fragment(html)
    assert page |> LazyHTML.query("tbody a") |> LazyHTML.text() =~ "MyAppWeb.BusyLive"
    assert page |> LazyHTML.query("tbody") |> LazyHTML.text() =~ "MyAppWeb.IdleLive"
    refute page |> LazyHTML.query("tbody a") |> LazyHTML.text() =~ "MyAppWeb.IdleLive"
  end

  test "has no links alone in the host's own LiveView, which may not have the dashboard" do
    view = host_page(Phantom.Dashboard.Phoenix)
    assert has_element?(view, "tbody td", "Phantom.DashboardTest.PageLive")
    refute has_element?(view, "tbody a")
  end

  test "never reads the state of a LiveView whose link is followed" do
    %{pid: pid} = host_page(Overview)
    view = open("/runtime/phoenix")
    :erlang.trace(pid, true, [:receive])
    follow(view, "Phantom.DashboardTest.PageLive")
    assert has_element?(view, "#processes tbody td", inspect(pid))
    refute_received {:trace, ^pid, :receive, {:system, _from, _request}}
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
