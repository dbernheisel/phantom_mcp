defmodule Phantom.Dashboard.MetricsTest do
  # Not async: a node listens for one reader at a time.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Metrics
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Traffic
  alias Phantom.Tools.Runtime.MetricsBuffer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @app Phantom.DashboardTest.Metrics

  defp open(runtime_opts) do
    session = %{"page" => Metrics, "runtime_opts" => [max_window_ms: 300] ++ runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp rows(view, table \\ "table") do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#{table} tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  test "shows each metric with the values its kind has, in its unit" do
    Traffic.repeat(&@app.checkout/0)
    view = open(metrics: @app)

    assert has_element?(view, "header .meta", "Phantom.DashboardTest.Metrics.metrics/0")
    assert has_element?(view, "header .meta", "measured for 300 ms")

    assert [
             ["dashboard_test.checkout.count", "method=post", n, "–", "–", "–", "–"],
             ["dashboard_test.checkout.duration", "method=post", n, "–", "–", "105 ms", "105 ms"],
             ["dashboard_test.checkout.items", "method=post", n, sum, "–", "–", "–"],
             ["dashboard_test.checkout.memory", "", n, "–", "2.0 MB", "–", "–"]
           ] = view |> rows() |> Enum.sort()

    assert sum == Phantom.Dashboard.Components.format_number(String.to_integer(n) * 1_500)
    refute has_element?(view, "h2", "History")
    refute has_element?(view, "th", "Node")
  end

  test "shows what a MetricsBuffer keeps, with the history", %{test: buffer} do
    start_supervised!({MetricsBuffer, name: buffer, metrics: @app})
    for _ <- 1..2, do: @app.checkout()
    view = open(metrics: @app, metrics_buffer: buffer, metrics_history: {@app, :history, []})

    assert has_element?(view, "header .meta", "the last 10 minutes")
    refute has_element?(view, "header .meta", "measured for")

    assert [
             ["dashboard_test.checkout.count", "method=post", "2", "–", "–", "–", "–"],
             [
               "dashboard_test.checkout.duration",
               "method=post",
               "2",
               "–",
               "–",
               "105 ms",
               "105 ms"
             ],
             ["dashboard_test.checkout.items", "method=post", "2", "3,000", "–", "–", "–"],
             ["dashboard_test.checkout.memory", "", "2", "–", "2.0 MB", "–", "–"]
           ] = view |> rows("#page-window table") |> Enum.sort()

    assert [["dashboard_test.checkout.memory" | _]] = rows(view, "#page-history table")
  end

  test "shows a long duration in the units a person counts in", %{test: buffer} do
    metrics = {@app, :long}
    start_supervised!({MetricsBuffer, name: buffer, metrics: metrics})
    @app.backup(2_085.6)
    view = open(metrics: metrics, metrics_buffer: buffer)

    assert [["dashboard_test.backup.duration", "", "1", "–", "–", mean, mean]] = rows(view)
    assert mean == "34m 46s"
  end

  test "doesn't say how long it measured when a MetricsBuffer has no events", %{test: buffer} do
    start_supervised!({MetricsBuffer, name: buffer, metrics: @app})
    view = open(metrics: @app, metrics_buffer: buffer)
    assert has_element?(view, ".notes", "No events to measure")
    refute has_element?(view, "header .meta", "measured for")
  end

  test "says that it listens, and for how long, while it does" do
    session = %{"page" => Metrics, "runtime_opts" => [metrics: @app, max_window_ms: 300]}
    {:ok, view, html} = live_isolated(build_conn(), PageLive, session: session)

    assert html =~ "Without a MetricsBuffer for them, this listens for 300 ms first."
    render_async(view, @timeout)
    refute has_element?(view, "[role=status]")
  end

  test "names the node of each row while it shows all of them" do
    Traffic.repeat(&@app.checkout/0)
    view = open(metrics: @app)
    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", to_string(node()))
  end

  test "shows the history that the application keeps apart, with when it's from" do
    view = open(metrics: @app, metrics_history: {@app, :history, []})
    assert has_element?(view, "h2", "History")

    assert [["dashboard_test.checkout.memory", "", "2", "–", "3.0 MB", "–", "–", from_to]] =
             rows(view, "h2 + div table")

    assert from_to =~ ~r/^2025-12-23 14:26:40 to 2025-12-23 14:27:40$/
  end

  test "says which metrics had no events" do
    view = open(metrics: @app)
    assert has_element?(view, ".notes", "No events to measure")
    refute has_element?(view, "table")
  end

  test "says when the application's function fails" do
    view = open(metrics: {@app, :broken})
    assert has_element?(view, "header .meta", "Phantom.DashboardTest.Metrics.broken/0")
    assert has_element?(view, "[role=alert]", "raised RuntimeError")
  end

  test "is dimmed until the router names the metrics, and says how" do
    open = fn path -> with {:ok, view, _html} <- live(build_conn(), path), do: view end
    assert has_element?(open.("/hosting"), "nav a", ~r/^\s*Metrics\s*$/)

    view = open.("/runtime")
    refute has_element?(view, "nav a", "Metrics")
    assert has_element?(view, "nav button[popovertarget=unavailable-metrics]", "Metrics")

    assert has_element?(
             view,
             "#unavailable-metrics",
             "runtime_opts: [metrics: MyAppWeb.Telemetry]"
           )

    view = open([])
    assert has_element?(view, "#page p", "runtime_opts: [metrics: MyAppWeb.Telemetry]")
    refute has_element?(view, ".notes")
  end
end
