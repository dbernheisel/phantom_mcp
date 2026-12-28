defmodule Phantom.Dashboard.SupervisorsTest do
  # Not async: starts nodes, which the page has a tab for.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Supervisors
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp pick(view, application) do
    view |> element("form", "Application") |> render_change(%{"application" => application})
    render_async(view, @timeout)
  end

  test "opens on the tree of the application whose endpoint serves it" do
    view = open("/runtime/supervisors")

    assert has_element?(view, "option[selected][value=phantom_mcp_dashboard]")
    assert has_element?(view, "tbody tr:nth-child(1)", "Phantom.Dashboard.Supervisor")
    assert has_element?(view, "tbody tr:nth-child(1) td.num", "1")
    assert has_element?(view, "tbody tr:nth-child(2)", "Phantom.Dashboard.History")
    assert has_element?(view, "tbody tr:nth-child(2) .indent")

    assert has_element?(
             view,
             "tbody tr:nth-child(2) td",
             ~r/History\s+Phantom.Dashboard.History.ETSStore/
           )

    assert has_element?(view, ".tabs button", "1 running")
  end

  test "picks among the applications that run processes" do
    view = open("/runtime/supervisors")
    assert has_element?(view, "option[value=phoenix_pubsub]")
    refute has_element?(view, "option[value=lazy_html]")

    pick(view, "kernel")
    assert has_element?(view, "option[selected][value=kernel]")
    assert has_element?(view, "tbody tr:nth-child(1)", ":kernel_sup")
  end

  test "has a tab for each node, and shows the picked one's tree" do
    {peer, other} = Peer.start(:dashboard_tab)
    on_exit(fn -> Peer.stop(peer, other) end)
    view = open("/runtime/supervisors")

    assert has_element?(view, ".tabs button[aria-pressed=true]", to_string(node()))
    assert has_element?(view, ".tabs button", "Not running here")
    refute has_element?(view, "#supervisors-nodes")

    pick(view, "kernel")
    refute has_element?(view, ".tabs button", "Not running here")
    view |> element(".tabs button", to_string(other)) |> render_click()
    assert_patch(view, "/runtime/supervisors?node=#{URI.encode_www_form(to_string(other))}")
    render_async(view, @timeout)
    assert has_element?(view, ".tabs button[aria-pressed=true]", to_string(other))
    assert has_element?(view, "option[selected][value=kernel]")
    assert has_element?(view, "tbody tr:nth-child(1)", ":kernel_sup")
  end

  test "each node's rows are capped apart, and its tab says so" do
    {peer, other} = Peer.start(:dashboard_capped)
    on_exit(fn -> Peer.stop(peer, other) end)

    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive,
        session: %{"page" => Supervisors, "runtime_opts" => [max_rows: 3]}
      )

    render_async(view, @timeout)
    pick(view, "kernel")

    for node <- [node(), other],
        do: assert(has_element?(view, ".tabs button", ~r/#{node}\s+3 of \d+ read: \d running/))

    assert has_element?(view, "tbody tr:nth-child(1) td.num", ~r{\d\+})
  end

  test "lists every child of a tree with more than the runtime's 100 rows" do
    spec = {DynamicSupervisor, name: :dashboard_many, strategy: :one_for_one}
    {:ok, many} = Supervisor.start_child(Phantom.Dashboard.Supervisor, spec)

    on_exit(fn ->
      :ok = Supervisor.terminate_child(Phantom.Dashboard.Supervisor, :dashboard_many)
      Supervisor.delete_child(Phantom.Dashboard.Supervisor, :dashboard_many)
    end)

    for _child <- 1..150,
        do: {:ok, _pid} = DynamicSupervisor.start_child(many, {Agent, fn -> :ok end})

    view = open("/runtime/supervisors")
    assert has_element?(view, ".tabs button", ~r/#{node()}\s*152 running/)
    assert has_element?(view, "tbody tr:nth-child(1) td.num", "2")
    assert has_element?(view, "tbody tr", "Phantom.Dashboard.History")

    view |> element(".seg button", "Map") |> render_click()
    assert has_element?(view, ~s([data-source*="150 children"]))
  end

  test "a supervisor that doesn't answer has an error row beside the others" do
    spec = {DynamicSupervisor, name: :dashboard_unanswering, strategy: :one_for_one}
    {:ok, stuck} = Supervisor.start_child(Phantom.Dashboard.Supervisor, spec)

    on_exit(fn ->
      :ok = Supervisor.terminate_child(Phantom.Dashboard.Supervisor, :dashboard_unanswering)
      Supervisor.delete_child(Phantom.Dashboard.Supervisor, :dashboard_unanswering)
    end)

    :ok = :sys.suspend(stuck)
    view = open("/runtime/supervisors")

    error = "Couldn't list the children: timed out listing children"
    assert has_element?(view, "tbody tr:nth-child(1)", "Phantom.Dashboard.Supervisor")
    assert has_element?(view, "tbody tr", ":dashboard_unanswering")
    assert has_element?(view, "tbody tr .bad", error)
    assert has_element?(view, "tbody tr", "Phantom.Dashboard.History")
    assert has_element?(view, ".tabs button", ~r/#{node()}\s*2 running/)
    refute has_element?(view, "[role=alert]")
  end

  test "a node that times out is named, and its tab says so" do
    {os_pid, stuck} = Peer.start_stuck(:dashboard_stuck_tree)
    on_exit(fn -> Peer.kill(os_pid, stuck) end)
    view = open("/hurried/supervisors")

    assert has_element?(view, "[role=alert]", "Partial: #{stuck} timed out after 1 s")
    assert has_element?(view, ".tabs button", ~r/#{stuck}\s+Didn't answer/)
    assert has_element?(view, "tbody tr:nth-child(1)", "Phantom.Dashboard.Supervisor")
  end

  test "draws the tree as a map" do
    view = open("/runtime/supervisors")
    refute has_element?(view, "[phx-hook]")
    view |> element(".seg button", "Map") |> render_click()

    refute has_element?(view, "table")

    assert has_element?(
             view,
             ~s([phx-hook=RuntimeMap][data-source*="Phantom.Dashboard.Supervisor"])
           )

    assert has_element?(view, ~s([data-source*="-->"]))
    assert has_element?(view, "[data-label*='The supervision tree of phantom_mcp_dashboard']")
  end

  # As its own node writes it.
  defp local_pid(pid), do: pid |> inspect() |> Phantom.Dashboard.ProcessReader.local_pid()

  test "each running process links to its page, on the node shown" do
    {peer, other} = Peer.start(:dashboard_tree_links)
    on_exit(fn -> Peer.stop(peer, other) end)
    view = open("/runtime/supervisors?#{URI.encode_query(node: other)}")
    pick(view, "kernel")

    # The top is known by its name only, and the others by their pids.
    assert has_element?(view, "tbody tr:nth-child(1) a[href*='process=%3Akernel_sup']")
    pid = other |> :erpc.call(Process, :whereis, [:code_server]) |> local_pid()
    link = "tbody a[href*='#{URI.encode_www_form(pid)}']"
    assert has_element?(view, link, ":code_server")

    view |> element(link) |> render_click()
    assert_patch(view, "/runtime/processes?#{URI.encode_query(node: other, process: pid)}")
    render_async(view, @timeout)
    assert has_element?(view, "h1", pid)
  end

  test "the map's boxes link to their processes" do
    view = open("/runtime/supervisors")
    view |> element(".seg button", "Map") |> render_click()
    pid = Phantom.Dashboard.History |> Process.whereis() |> inspect() |> URI.encode_www_form()

    assert has_element?(view, "[data-source*='click n0_0 href'][data-source*='#{pid}']")
    assert has_element?(view, "[phx-hook=RuntimeMap] [role=group]")
  end

  test "has no links in a host's own LiveView, which has no page for a process" do
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => Supervisors})
    render_async(view, @timeout)
    assert has_element?(view, "tbody tr", "Phantom.Dashboard.Supervisor")
    refute has_element?(view, "tbody a")
  end

  test "has only the table without the script that draws maps" do
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => Supervisors})
    render_async(view, @timeout)
    refute has_element?(view, ".seg")
    assert has_element?(view, "tbody tr", "Phantom.Dashboard.Supervisor")
  end
end
