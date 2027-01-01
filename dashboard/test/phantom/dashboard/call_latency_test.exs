defmodule Phantom.Dashboard.CallLatencyTest do
  # Not async: a node runs one trace at a time.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.CallLatency
  alias Phantom.DashboardTest.Billing
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Traffic
  alias Phantom.Tools.Runtime

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path \\ "/runtime/call-latency") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  # Long enough for some traffic, even on a busy machine.
  defp open_with_traffic do
    session = %{"page" => CallLatency, "runtime_opts" => [max_window_ms: 300]}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp measure(view, process) do
    view |> element("form.start") |> render_submit(%{"target" => process})
    render_async(view, @timeout)
    view
  end

  defp rows(view, heading) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[aria-label='#{heading}'] tbody tr")
    |> Enum.map(fn row ->
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end)
  end

  test "is off, and starts nothing, until the router turns tracing on" do
    start_supervised!({Billing, MyApp.Billing})
    view = open("/hurried/call-latency")

    assert has_element?(
             view,
             "nav button[popovertarget=unavailable-call-latency]",
             "Call latency"
           )

    assert has_element?(view, "#unavailable-call-latency b", "Call latency is off")
    assert has_element?(view, "main", "tracing: true")
    refute has_element?(view, "form.start")

    # Whoever can open the page can send what its form would.
    view
    |> with_target("main > div")
    |> render_submit("start_trace", %{"target" => "MyApp.Billing"})

    render_async(view, @timeout)

    refute has_element?(view, "main h2")
  end

  test "times the messages of the GenServer asked for" do
    start_supervised!({Billing, MyApp.Billing})
    Traffic.repeat(fn -> Billing.charge(MyApp.Billing) end)
    view = open_with_traffic()

    assert has_element?(view, "header .meta", "No trace running")
    assert has_element?(view, "header .meta", "checked at")
    assert has_element?(view, "form button", "Measure for 300 ms")
    refute has_element?(view, "main h2")

    measure(view, "MyApp.Billing")
    assert has_element?(view, "h2", ~r/MyApp.Billing\s+#PID<.*>, 300 ms from \d\d:\d\d:\d\d UTC/)
    assert has_element?(view, "dt", "Busy")
    assert has_element?(view, "dd", ~r/^\s*\d+\.\d%\s*$/)
    assert has_element?(view, "dt", "Messages handled")
    assert has_element?(view, "dt", "Waiting now")

    assert [["call :charge", count | times]] = rows(view, "Messages")
    assert String.to_integer(count) > 0
    assert length(times) == 5
    assert Enum.all?(times, &(&1 =~ ~r/^[\d.]+ (µs|ms)$/))
    assert [["#PID<" <> _, _calls, _all, _longest]] = rows(view, "Callers")
    refute render(view) =~ "secret"
    assert has_element?(view, "input[name=target][value='MyApp.Billing']")
  end

  test "has the label of a caller first" do
    start_supervised!({Billing, MyApp.LabeledBilling})

    Traffic.repeat(fn ->
      Process.set_label({:checkout, 42})
      Billing.charge(MyApp.LabeledBilling)
    end)

    view = measure(open_with_traffic(), "MyApp.LabeledBilling")
    assert [[caller | _times]] = rows(view, "Callers")
    assert caller =~ ~r/^{:checkout, 42} \(#PID<[\d.]+>\)$/
  end

  test "says when the GenServer handled nothing" do
    start_supervised!({Billing, MyApp.Idle})
    view = measure(open(), "MyApp.Idle")
    assert has_element?(view, "p", "It handled no messages")
    refute has_element?(view, "table")
  end

  test "says why it can't time what's asked for" do
    view = open()
    measure(view, "MyApp.Nobody")
    assert has_element?(view, "[role=alert]", "No process is registered as MyApp.Nobody.")

    measure(view, "user")
    assert has_element?(view, "[role=alert]", "user isn't a GenServer.")

    measure(view, "  ")
    assert has_element?(view, "[role=alert]", "Name a GenServer, or give its pid.")
  end

  test "says nothing of a trace on a node that's gone" do
    view = open("/runtime/call-latency?node=gone@127.0.0.1")
    assert has_element?(view, "[role=alert]", "gone@127.0.0.1: not connected")
    refute has_element?(view, "header .meta span", ~r/^\s*$/)
  end

  test "starts only when asked to" do
    # As a trace that runs, so another one fails.
    Process.register(self(), Runtime.Trace)
    view = open()
    assert has_element?(view, "header .meta", "A trace is running")

    view |> element("header button", "Refresh") |> render_click()
    render_async(view, @timeout)
    view |> element("#call-latency-start") |> render_change(%{"target" => "Logger"})
    view |> element("#call-latency-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    refute has_element?(view, "[role=alert]")
    assert has_element?(view, "input[name=target][value=Logger]")

    measure(view, "logger")
    assert has_element?(view, "[role=alert]", "A trace is already running on this node.")
  end

  test "times on the node picked, and on each of them" do
    {peer, other} = Peer.start(:dashboard_call_latency)
    on_exit(fn -> Peer.stop(peer, other) end)
    {:ok, _pid} = :erpc.call(other, Billing, :start, [MyApp.Away])

    # Loads the code there first, which is slow on a busy machine.
    args = %{"process" => "MyApp.Away", "window_ms" => 1}
    {:ok, _result} = :erpc.call(other, Runtime, :call_latency, [args])

    view = open("/runtime/call-latency?node=#{other}")
    measure(view, "MyApp.Away")
    assert has_element?(view, "h2", "MyApp.Away")
    refute has_element?(view, "[role=alert]")

    # What was measured on one node says nothing about another.
    view |> element("#call-latency-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    refute has_element?(view, "main h2")

    measure(view, "MyApp.Away")
    assert has_element?(view, "h2", ~r/MyApp.Away\s+#{other}, /)

    assert has_element?(
             view,
             "[role=alert]",
             "#{node()}: No process is registered as MyApp.Away."
           )
  end
end
