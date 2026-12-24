defmodule Phantom.Dashboard.TelemetryTest do
  # Not async: the page listens to every event of the node.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Telemetry
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Traffic

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(runtime_opts \\ [max_window_ms: 300]) do
    session = %{"page" => Telemetry, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp job(outcome, ms) do
    metadata = %{job: %{worker: "MyApp.SendReceipt", queue: "mailers"}}
    :telemetry.execute([:oban, :job, outcome], %{duration: native(ms)}, metadata)
  end

  defp request(route, ms) do
    metadata = %{conn: %{method: "GET"}, route: route}
    :telemetry.execute([:phoenix, :router_dispatch, :stop], %{duration: native(ms)}, metadata)
  end

  defp rows(view) do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  test "shows how often each thing ran and how long it took, slowest first" do
    Traffic.repeat(fn ->
      request("/cart", 65)
      request("/", 4)
      job(:exception, 2_300)
    end)

    view = open()

    assert has_element?(view, "header .meta", "3 names, slowest p95 first")
    assert has_element?(view, "header .meta", "listened for 300 ms")

    assert [
             ["MyApp.SendReceipt (mailers)", "Job", jobs, jobs, "2.3 s", "2.3 s", "2.3 s"],
             ["GET /cart", "Request", _count, "0", "65 ms", "65 ms", "65 ms"],
             ["GET /", "Request", _, "0", "4 ms", "4 ms", "4 ms"]
           ] = rows(view)

    assert has_element?(view, "td .warn", jobs)
    refute has_element?(view, "th", "Node")
  end

  test "names the node of each row while it shows all of them" do
    Traffic.repeat(fn -> request("/cart", 65) end)
    view = open()
    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", to_string(node()))
  end

  test "says how many rows a cap left out, once" do
    Traffic.repeat(fn -> for route <- ~w[/a /b /c], do: request(route, 1) end)
    view = open(max_window_ms: 300, max_rows: 2)
    assert has_element?(view, "header .meta", "Top 2 of 3, slowest p95 first")
    refute has_element?(view, ".notes")
  end

  test "says when nothing ran" do
    view = open(max_window_ms: 1)
    assert has_element?(view, "#page p", "Nothing finished while it listened")
    refute has_element?(view, "table")
  end
end
