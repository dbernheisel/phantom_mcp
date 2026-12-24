defmodule Phantom.Dashboard.WorthALookTest do
  # Not async: reads every process of the node, and starts others.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.WorthALook
  alias Phantom.DashboardTest.Busy
  alias Phantom.DashboardTest.Library
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @page "#worth-a-look"

  defp open(path \\ "/runtime") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp busy(name, waiting, node \\ node()) do
    pid = Busy.start(name, node, waiting)
    on_exit(fn -> Busy.kill(pid) end)
    pid
  end

  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  test "is the first page, and opens on every node" do
    view = open()

    assert has_element?(view, "nav li:first-child a[aria-current=page]", "Worth a look")
    assert has_element?(view, "h1", "Worth a look")
    assert has_element?(view, "#{@page}-nodes option[selected][value=all]")
    assert hd(texts(view, "nav a")) == "Worth a look"
  end

  test "says what it checked when it finds nothing" do
    view = open()

    assert has_element?(view, "#{@page} header .meta", "No findings on 1 node")
    refute has_element?(view, "#{@page} li .urgency")
    assert has_element?(view, @page, "Nothing found. Every node answered. Message queues")
    assert has_element?(view, @page, "CPU queues weren't checked: os_mon isn't running")
    assert has_element?(view, @page, "Errors weren't checked: no ErrorBuffer keeps them")
    refute has_element?(view, "nav .count")
  end

  test "lists the worst first, each with its urgency, node and page" do
    busy(:findings_soon, 100)
    busy(:findings_now, 1_000)
    view = open()

    assert has_element?(view, "#{@page} header .meta", "2 findings on 1 node")

    assert texts(view, "#{@page} .findings p") == [
             "1,000 messages are waiting for :findings_now",
             "100 messages are waiting for :findings_soon"
           ]

    assert has_element?(view, "#{@page} li:first-child .hot", "Act now")
    assert has_element?(view, "#{@page} li:last-child .warn", "Soon")
    assert texts(view, "#{@page} li .mute") == List.duplicate(to_string(node()), 2)
    assert texts(view, "#{@page} li a") == List.duplicate("Open the process", 2)
    assert has_element?(view, @page, "Nothing else found.")

    view |> element("#{@page} li:first-child a") |> render_click()
    query = URI.encode_query(node: node(), process: ":findings_now")
    assert_patch(view, "/runtime/processes?#{query}")
    render_async(view, @timeout)
    assert has_element?(view, "h1", ":findings_now")
  end

  test "the sidebar has how many there are, on every page once they're read" do
    pid = busy(:findings_counted, 100)
    view = open()
    assert has_element?(view, "nav a[aria-current=page] .count", ~r/^\s*1\s*$/)

    view |> element("nav a", "System") |> render_click()
    assert has_element?(view, "nav a:not([aria-current]) .count", ~r/^\s*1\s*$/)

    Busy.kill(pid)
    view |> element("nav a", "Worth a look") |> render_click()
    render_async(view, @timeout)
    refute has_element?(view, "nav .count")
  end

  test "Refresh reads again" do
    view = open()
    busy(:findings_later, 100)
    refute has_element?(view, "#{@page} .findings")

    view |> element("#{@page} button", "Refresh") |> render_click()
    render_async(view, @timeout)
    assert has_element?(view, "#{@page} .findings li", ":findings_later")
    assert has_element?(view, "nav .count", "1")
  end

  test "a node picked has its own findings, and the sidebar still counts them all" do
    {peer, other} = Peer.start(:dashboard_findings)
    on_exit(fn -> Peer.stop(peer, other) end)
    busy(:findings_here, 100)
    Busy.start(:findings_there, other, 100)
    view = open()
    assert has_element?(view, "#{@page} header .meta", ~r/\d findings on 2 nodes/)

    view |> element("#{@page}-nodes") |> render_change(%{"node" => to_string(other)})
    render_async(view, @timeout)

    assert has_element?(view, "#{@page} header .meta", "1 finding on #{other}")
    assert has_element?(view, "#{@page} .findings li", ":findings_there")
    refute has_element?(view, "#{@page} .findings li", ":findings_here")
    assert has_element?(view, @page, "Nothing else found on #{other}, which answered.")
    refute has_element?(view, @page, "Memory wasn't compared")

    # A third, when this node happens to use twice the other's memory.
    assert [count] = texts(view, "nav .count")
    assert count in ["2", "3"]
  end

  test "a node that doesn't answer is Act now" do
    {os_pid, stuck} = Peer.start_stuck(:dashboard_findings_stuck)
    on_exit(fn -> Peer.kill(os_pid, stuck) end)
    view = open("/hurried")

    assert has_element?(view, "#{@page} li:first-child .hot", "Act now")
    assert has_element?(view, "#{@page} li:first-child", "#{stuck} doesn't answer")
    assert has_element?(view, "#{@page} li:first-child a", "Open Overview")
    assert has_element?(view, "#{@page} header .meta", "1 finding on 2 nodes")
    refute has_element?(view, @page, "Every node answered")
    assert has_element?(view, "nav .count", "1")

    view |> element("#{@page}-nodes") |> render_change(%{"node" => to_string(node())})
    render_async(view, @timeout)
    assert has_element?(view, @page, "Nothing found on #{node()}, which answered.")
    refute has_element?(view, @page, "Every node answered")
    assert has_element?(view, "nav .count", "1")
  end

  test "says when a node has more processes than the runtime looks at" do
    busy(:findings_unseen, 5_000)
    session = %{"page" => WorthALook, "runtime_opts" => [max_window_ms: 20, max_collect: 20]}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)

    assert has_element?(view, "#page .notes", "Looked at the first 20 processes only.")
    refute has_element?(view, "#page p", "Message queues")
  end

  test "leaves out DB pool without DBConnection, and says so" do
    Library.unload(:db_connection, DBConnection)

    assert has_element?(
             open(),
             @page,
             "Database connections weren't checked: this application doesn't have DBConnection"
           )
  end

  test "works alone in the host's own LiveView, without links to other pages" do
    busy(:findings_alone, 100)
    session = %{"page" => WorthALook}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)

    assert has_element?(view, "#page-nodes option[selected][value=all]")
    assert has_element?(view, "#page .findings li", ":findings_alone")
    refute has_element?(view, "#page a")

    view |> element("#page-nodes") |> render_change(%{"node" => to_string(node())})
    render_async(view, @timeout)
    assert has_element?(view, "#page-nodes option[selected][value='#{node()}']")
    assert has_element?(view, "#page header .meta", "1 finding on #{node()}")
  end

  test "the dashboard ignores a message that a host's hook lets through" do
    view = open()
    send(view.pid, :from_a_host)
    assert render(view) =~ "Worth a look"
  end
end
