defmodule Phantom.Dashboard.MetricsTest do
  # Not async: the sidebar looks for the buffer by its default name.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Metrics
  alias Phantom.DashboardTest.PageLive
  alias Phantom.Tools.Runtime.MetricsBuffer

  @endpoint Phantom.DashboardTest.Endpoint
  @app Phantom.DashboardTest.Metrics
  @named "runtime_opts: [metrics: MyAppWeb.Telemetry]"

  # Fails when a read takes as long as it once listened for.
  @timeout to_timeout(second: 5)

  defp open(runtime_opts) do
    session = %{"page" => Metrics, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp start_buffer(opts \\ []),
    do: start_supervised!({MetricsBuffer, Keyword.merge([metrics: @app], opts)})

  defp rows(view, table \\ "table") do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#{table} tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  test "shows each metric with the values its kind has, in its unit, at once" do
    start_buffer()
    for _ <- 1..2, do: @app.checkout()
    view = open(metrics: @app)

    assert has_element?(view, "header .meta", "Phantom.DashboardTest.Metrics.metrics/0")
    assert has_element?(view, "header .meta", "the last 10 minutes")
    refute has_element?(view, ".notes")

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

    refute has_element?(view, "h2", "History")
    refute has_element?(view, "th", "Node")
  end

  test "Refresh reads what the buffer kept since" do
    start_buffer()
    @app.checkout()
    view = open(metrics: @app)
    assert Enum.all?(rows(view), &(Enum.at(&1, 2) == "1"))

    @app.checkout()
    view |> element("header button", "Refresh") |> render_click()
    render_async(view, @timeout)
    assert [_, _, _, _] = rows(view)
    assert Enum.all?(rows(view), &(Enum.at(&1, 2) == "2"))
  end

  test "reads a MetricsBuffer of another name, with the history", %{test: buffer} do
    start_buffer(name: buffer)
    @app.checkout()
    view = open(metrics: @app, metrics_buffer: buffer, metrics_history: {@app, :history, []})
    assert [_, _, _, _] = rows(view, "#page-window table")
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

  test "says how to add a MetricsBuffer to a node without one, and never listens" do
    view = open(metrics: @app)
    assert has_element?(view, ".notes", "MetricsBuffer runs on #{node()}")
    assert has_element?(view, ".notes", "Add Phantom.Tools.Runtime.MetricsBuffer")
    refute has_element?(view, "header .meta", "the last 10 minutes")
    refute has_element?(view, "table")
  end

  test "names the node of each row while it shows all of them" do
    start_buffer()
    @app.checkout()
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
    start_buffer()
    view = open(metrics: @app)
    assert has_element?(view, ".notes", "No events to measure")
    refute has_element?(view, "table")
  end

  test "says when the application's function fails" do
    view = open(metrics: {@app, :broken})
    assert has_element?(view, "header .meta", "Phantom.DashboardTest.Metrics.broken/0")
    assert has_element?(view, "[role=alert]", "raised RuntimeError")
  end

  test "is dimmed until the router names the metrics and their buffer runs, and says how" do
    open = fn path -> with {:ok, view, _html} <- live(build_conn(), path), do: view end

    dimmed = fn path ->
      view = open.(path)
      refute has_element?(view, "nav a", ~r/^\s*Metrics\s*$/)
      assert has_element?(view, "nav button[popovertarget=unavailable-metrics]", "Metrics")

      for step <- ["{Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry}", @named],
          do: assert(has_element?(view, "#unavailable-metrics", step))
    end

    dimmed.("/hosting")
    dimmed.("/runtime")
    start_buffer()
    assert has_element?(open.("/hosting"), "nav a", ~r/^\s*Metrics\s*$/)
    dimmed.("/runtime")
  end

  test "is dimmed while only a MetricsBuffer of another name runs", %{test: buffer} do
    start_buffer(name: buffer)
    refute Metrics.available?(metrics: @app)
    assert Metrics.available?(metrics: @app, metrics_buffer: buffer)
  end

  test "says how to show the metrics when opened without them" do
    view = open([])
    assert has_element?(view, "#page p", @named)
    refute has_element?(view, ".notes")
  end
end
