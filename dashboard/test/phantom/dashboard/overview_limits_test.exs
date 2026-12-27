defmodule Phantom.Dashboard.OverviewLimitsTest do
  # Not async: starts a node, which every node picker lists, and which answers with the
  # counts and limits of a test.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Stub
  alias Phantom.Tools.Runtime.Collect

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  @row %{
    memory: %{total: 5_000, processes: 1_000, ets: 1_000, binary: 1_000, atom: 1_000},
    process_count: 312,
    process_limit: 1_048_576,
    port_count: 16_384,
    port_limit: 65_536,
    atom_count: 996_148,
    atom_limit: 1_048_576,
    ets_count: 9_000,
    ets_limit: 8_192,
    io_input_bytes: 0,
    io_output_bytes: 0,
    run_queue: 0,
    cpu_run_queue: 0,
    io_run_queue: 0,
    uptime_ms: 183_600_999,
    delta: %{memory: %{total: 0}}
  }

  setup_all do
    {peer, node} = Peer.start(:dashboard_overview_limits)
    on_exit(fn -> Peer.stop(peer, node) end)
    {:ok, _} = :erpc.call(node, :application, :ensure_all_started, [:elixir])
    %{node: node}
  end

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp open_overview(node, row) do
    Stub.answer(node, Collect, :memory, [row])
    open("/runtime/overview?node=#{node}")
  end

  defp shown(view) do
    page = view |> render() |> LazyHTML.from_fragment()
    Map.new(Enum.zip(texts(page, "dt"), texts(page, "dd")))
  end

  defp texts(page, selector),
    do: page |> LazyHTML.query(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

  test "shows each count with its limit and how much of it that is", %{node: node} do
    assert %{
             "Process count" => "312 of 1,048,576 (<0.1%)",
             "Port count" => "16,384 of 65,536 (25%)",
             "Atom count" => "996,148 of 1,048,576 (95%)",
             "ETS table count" => "9,000 of 8,192 (109.9%)"
           } = node |> open_overview(@row) |> shown()
  end

  test "shows how long the node has been up", %{node: node} do
    assert %{"Uptime" => "2 d 3 h"} = node |> open_overview(@row) |> shown()
  end

  test "shows a count whose limit isn't a number", %{node: node} do
    row = @row |> Map.put(:process_limit, :unlimited) |> Map.delete(:port_limit)

    assert %{
             "Process count" => "312, no limit",
             "Port count" => "16,384, limit not reported",
             "Atom count" => "996,148 of 1,048,576 (95%)"
           } = node |> open_overview(row) |> shown()
  end

  test "Worth a look's finding for the atom limit leads to the atom count", %{node: node} do
    Stub.answer(node, Collect, :memory, [@row])
    view = open("/runtime")
    first = "#worth-a-look .findings li:first-child"
    assert has_element?(view, first, "Atoms are at 95% of their limit, 996,148 of 1,048,576")

    view |> element("#{first} a", "Open Overview") |> render_click()
    assert_patch(view, "/runtime/overview?#{URI.encode_query(node: node)}")
    render_async(view, @timeout)
    assert %{"Atom count" => "996,148 of 1,048,576 (95%)"} = shown(view)
  end
end
