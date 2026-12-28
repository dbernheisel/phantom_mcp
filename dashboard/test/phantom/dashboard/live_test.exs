defmodule Phantom.Dashboard.LiveTest do
  # Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Assets
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp pick(view, page, node) do
    view |> element("##{page}-nodes") |> render_change(%{"node" => node})
    render_async(view, @timeout)
  end

  defp options(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#overview-nodes option")
    |> LazyHTML.attribute("value")
  end

  test "is titled Runtime Dashboard and opens on Worth a look" do
    {:ok, view, html} = live(build_conn(), "/runtime")

    assert html |> LazyHTML.from_document() |> LazyHTML.query("title") |> LazyHTML.text() =~
             "Worth a look · Runtime Dashboard"

    assert has_element?(view, "nav b", "Runtime Dashboard")
    assert has_element?(view, "nav a[aria-current=page]", "Worth a look")
    assert has_element?(view, "h1", "Worth a look")
  end

  test "opens each page" do
    for {path, title} <- [
          "worth-a-look": "Worth a look",
          calls: "Calls",
          clients: "Clients",
          registry: "Registry",
          tasks: "Tasks",
          a2a: "A2A",
          "auth-failures": "Auth failures",
          "session-trace": "Session trace",
          overview: "Overview",
          system: "System",
          os: "OS",
          processes: "Processes",
          supervisors: "Supervisors",
          ets: "Tables",
          ports: "Ports",
          errors: "Errors",
          "call-latency": "Call latency",
          metrics: "Metrics",
          trace: "Trace",
          phoenix: "Phoenix",
          "db-pool": "DB pool",
          "db-stats": "DB stats",
          oban: "Oban",
          broadway: "Broadway"
        ] do
      {:ok, view, _html} = live(build_conn(), "/runtime/#{path}")
      assert has_element?(view, "##{path} h1", title)
      assert has_element?(view, "##{path} button", "Refresh")
    end
  end

  test "only the pages with a map say where the script is that draws one" do
    for path <-
          ~w[worth-a-look calls clients registry tasks a2a auth-failures session-trace overview system os ets ports errors call-latency
             metrics trace phoenix db-pool db-stats oban broadway] do
      refute has_element?(open("/runtime/#{path}"), "[data-script]")
    end

    for path <- ~w[processes?process=Phantom.Dashboard.Supervisor supervisors] do
      view = open("/runtime/#{path}")
      if path == "supervisors", do: view |> element(".seg button", "Map") |> render_click()

      assert has_element?(
               view,
               "[phx-hook=RuntimeMap][data-script='#{Assets.pele_path("/runtime")}']"
             )
    end
  end

  test "opens the page picked on a narrow screen" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    view |> element("#page-picker") |> render_change(%{"page" => "system"})
    assert_patch(view, "/runtime/system")
    assert has_element?(view, "h1", "System")
  end

  test "an unknown page is a 404" do
    assert_error_sent 404, fn -> get(build_conn(), "/runtime/nope") end
  end

  test "has no Sessions or Telemetry page, in the menu or at its old address" do
    view = open("/runtime/clients")
    assert has_element?(view, "nav a", "Clients")

    for page <- ~w[sessions telemetry] do
      refute has_element?(view, "nav a[href*='/#{page}']")
      refute has_element?(view, "nav option[value=#{page}]")

      for path <- ["/runtime/#{page}", "/runtime/#{page}?node=all"] do
        assert_error_sent 404, fn -> get(build_conn(), path) end
      end
    end
  end

  test "dims OS while os_mon isn't running, and says how to add it" do
    {:ok, view, _html} = live(build_conn(), "/runtime")
    refute has_element?(view, "nav a", "OS")
    assert has_element?(view, "nav button[popovertarget=unavailable-os]", "OS")
    assert has_element?(view, "#unavailable-os[popover]", ":os_mon to extra_applications")

    start_supervised!(%{
      id: :os_mon_sup,
      start: {Supervisor, :start_link, [[], [strategy: :one_for_one, name: :os_mon_sup]]}
    })

    {:ok, view, _html} = live(build_conn(), "/runtime")
    assert has_element?(view, "nav a", "OS")
    refute has_element?(view, "#unavailable-os")
  end

  test "reads this node until another is picked" do
    view = open("/runtime/overview")

    assert has_element?(view, "#overview-nodes option[selected][value='#{node()}']", "this node")
    assert has_element?(view, "#overview section", to_string(node()))
    assert has_element?(view, "#overview dd", "MB")
  end

  test "picks one connected node, or all of them" do
    {peer, other} = Peer.start(:dashboard_other)
    on_exit(fn -> Peer.stop(peer, other) end)

    view = open("/runtime/overview")
    assert options(view) == [to_string(node()), to_string(other), "all"]

    pick(view, "overview", to_string(other))
    assert has_element?(view, "#overview-nodes option[selected][value='#{other}']")
    assert has_element?(view, "#overview section", to_string(other))
    refute has_element?(view, "#overview section", to_string(node()))

    pick(view, "overview", "all")
    assert has_element?(view, "#overview section", to_string(other))
    assert has_element?(view, "#overview section", to_string(node()))
  end

  test "keeps the node picked in the address, from page to page" do
    view = open("/runtime/overview")
    pick(view, "overview", "all")
    assert_patch(view, "/runtime/overview?node=all")

    view |> element("nav a", "System") |> render_click()
    assert_patch(view, "/runtime/system?node=all")
    assert has_element?(view, "#system-nodes option[selected][value=all]")

    view |> element("#page-picker") |> render_change(%{"page" => "errors"})
    assert_patch(view, "/runtime/errors?node=all")

    assert has_element?(open("/runtime/system?node=all"), "#system option[selected][value=all]")
  end

  test "says when the node picked isn't connected any more" do
    view = open("/runtime/overview?node=gone@127.0.0.1")

    assert has_element?(view, "#overview [role=alert]", "gone@127.0.0.1: not connected")
    refute has_element?(view, "#overview [role=alert]", "Partial")
    assert has_element?(view, "#overview-nodes option[selected][value='gone@127.0.0.1']")
    refute has_element?(view, "#overview section")
  end

  test "a node that times out is named beside what the others returned" do
    {os_pid, stuck} = Peer.start_stuck(:dashboard_stuck)
    on_exit(fn -> Peer.kill(os_pid, stuck) end)

    # Opened before any is waited for, so they wait together.
    # Phoenix reads three things, which wait together too.
    [overview, system, os, errors, phoenix, alone] =
      for page <-
            ["overview?node=all", "system?node=all", "os?node=all", "errors?node=all"] ++
              ["phoenix?node=all", "system?node=#{stuck}"] do
        {:ok, view, _html} = live(build_conn(), "/hurried/#{page}")
        view
      end

    for {page, view} <- [
          overview: overview,
          system: system,
          os: os,
          errors: errors,
          phoenix: phoenix
        ] do
      render_async(view, @timeout)
      assert has_element?(view, "##{page} [role=alert]", "Partial: #{stuck} timed out after 1 s")
      refute has_element?(view, "##{page} [role=alert]", to_string(node()))
    end

    assert has_element?(system, "#system section", to_string(node()))

    render_async(alone, @timeout)
    assert has_element?(alone, "#system [role=alert]", "#{stuck} timed out after 1 s")
    refute has_element?(alone, "#system [role=alert]", "Partial")
  end
end
