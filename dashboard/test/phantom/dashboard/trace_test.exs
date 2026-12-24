defmodule Phantom.Dashboard.TraceTest do
  # Not async: a node runs one trace at a time.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Trace
  alias Phantom.DashboardTest.Billing
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Traffic
  alias Phantom.Tools.Runtime

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path \\ "/runtime/trace") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  # Long enough for some traffic, even on a busy machine.
  defp open_with_traffic do
    session = %{"page" => Trace, "runtime_opts" => [max_window_ms: 300]}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp run_trace(view, mode, target) do
    view |> element("form.start") |> render_change(%{"mode" => mode})
    view |> element("form.start") |> render_submit(%{"mode" => mode, "target" => target})
    render_async(view, @timeout)
    view
  end

  defp rows(view) do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  # Calls a GenServer named MyApp.Billing again and again, and returns who does.
  defp busy_billing do
    start_supervised!({Billing, MyApp.Billing})
    Traffic.repeat(fn -> Billing.charge(MyApp.Billing) end)
  end

  test "counts the calls to a module's functions" do
    busy_billing()
    view = open_with_traffic()
    assert has_element?(view, "header .meta", "No trace running")
    assert has_element?(view, "label", "Module")
    assert has_element?(view, "form button", "Start 300 ms trace")

    run_trace(view, "calls", "Phantom.DashboardTest.Billing")

    assert has_element?(
             view,
             "h2",
             ~r/Calls to Phantom.DashboardTest.Billing\s+300 ms from \d\d:\d\d:\d\d UTC/
           )

    assert [_, calls, time] = Enum.find(rows(view), &(hd(&1) =~ "Billing.charge/1"))

    assert String.to_integer(calls) > 0
    assert time =~ ~r/^[\d.]+ (µs|ms)$/
  end

  test "counts who sends messages to a process, and of what kind" do
    sender = inspect(busy_billing())
    view = run_trace(open_with_traffic(), "messages_to", "MyApp.Billing")
    assert has_element?(view, "label", "Process")
    assert has_element?(view, "h2", "Messages sent to MyApp.Billing")
    assert [[^sender, "call :charge", count]] = rows(view)
    assert String.to_integer(count) > 0
    refute render(view) =~ "secret"
  end

  test "lists what a process starts, links to and how it exits" do
    pid = start_supervised!({Task.Supervisor, name: MyApp.Tasks})
    Traffic.repeat(fn -> Task.Supervisor.start_child(MyApp.Tasks, fn -> :ok end) end)
    view = run_trace(open_with_traffic(), "exits", "MyApp.Tasks")
    assert has_element?(view, "h2", "What MyApp.Tasks starts, links to and how it exits")
    assert ["spawn", "#PID<" <> _, _function] = Enum.find(rows(view), &(hd(&1) == "spawn"))
    assert Process.alive?(pid)
  end

  test "says when there was nothing to see" do
    start_supervised!({Billing, MyApp.Idle})
    view = run_trace(open(), "messages_to", "MyApp.Idle")
    assert has_element?(view, "p", "Nothing happened in that time.")
    refute has_element?(view, "table")
  end

  test "says why it can't trace what's asked for" do
    view = open()
    run_trace(view, "calls", "MyApp.NoSuchModule")
    assert has_element?(view, "[role=alert]", "No module MyApp.NoSuchModule is loaded.")
    run_trace(view, "calls", "")
    assert has_element?(view, "[role=alert]", "Name a module.")
    run_trace(view, "exits", "")
    assert has_element?(view, "[role=alert]", "Name a process, or give its pid.")
  end

  test "ignores a form that its page can't send" do
    view = open()
    view |> element("form.start") |> render_change(%{"target" => "Phantom.DashboardTest.Billing"})

    for params <- [
          %{"mode" => "bogus", "target" => "Phantom.DashboardTest.Billing"},
          %{"mode" => ["calls"], "target" => "Phantom.DashboardTest.Billing"},
          %{"mode" => "calls", "target" => %{"a" => "b"}}
        ],
        event <- ~w[change_target start_trace] do
      form = element(view, "form.start")

      if event == "start_trace",
        do: render_submit(form, params),
        else: render_change(form, params)

      render_async(view, @timeout)
      assert has_element?(view, "#trace-start")
    end

    view
    |> element("form.start")
    |> render_submit(%{"mode" => "bogus", "target" => "Phantom.DashboardTest.Billing"})

    assert has_element?(view, "[role=alert]", "Pick what to trace.")
  end

  test "says nothing of a trace on a node that's gone" do
    view = open("/runtime/trace?node=gone@127.0.0.1")
    assert has_element?(view, "[role=alert]", "gone@127.0.0.1: not connected")
    refute has_element?(view, "header .meta span", ~r/^\s*$/)
  end

  test "starts on a click only, and never while another runs" do
    # As a trace that runs, so another one fails.
    Process.register(self(), Runtime.Trace)
    view = open()
    assert has_element?(view, "header .meta", "A trace is running")

    view
    |> element("#trace-start")
    |> render_change(%{"mode" => "calls", "target" => "Phantom.DashboardTest.Billing"})

    view |> element("header button", "Refresh") |> render_click()
    render_async(view, @timeout)

    for picked <- ["all", to_string(node())] do
      view |> element("#trace-nodes") |> render_change(%{"node" => picked})
      render_async(view, @timeout)
    end

    refute has_element?(view, "[role=alert]")
    refute has_element?(view, "main h2")

    run_trace(view, "calls", "Phantom.DashboardTest.Billing")
    assert has_element?(view, "[role=alert]", "A trace is already running on this node.")

    Process.unregister(Runtime.Trace)
    view |> element("header button", "Refresh") |> render_click()
    render_async(view, @timeout)
    assert has_element?(view, "header .meta", "No trace running")
  end

  test "keeps to one trace when it's asked for twice" do
    busy_billing()
    view = open_with_traffic()

    start = fn target ->
      view |> element("#page-start") |> render_submit(%{"mode" => "calls", "target" => target})
    end

    start.("Phantom.DashboardTest.Billing")
    assert has_element?(view, "form button[disabled]", "Tracing…")
    start.("Agent")
    render_async(view, @timeout)
    assert has_element?(view, "h2", "Calls to Phantom.DashboardTest.Billing")
    refute has_element?(view, "[role=alert]")
    refute has_element?(view, "form button[disabled]")
  end

  test "keeps what it traced until the next trace, through a refresh" do
    busy_billing()
    view = run_trace(open(), "calls", "Phantom.DashboardTest.Billing")
    view |> element("header button", "Refresh") |> render_click()
    render_async(view, @timeout)
    assert has_element?(view, "h2", "Calls to Phantom.DashboardTest.Billing")
  end

  test "traces each node on its own while it shows all of them" do
    {peer, other} = Peer.start(:dashboard_trace)
    on_exit(fn -> Peer.stop(peer, other) end)
    busy_billing()

    # Only the other node's trace is taken.
    {:module, Billing} = :erpc.call(other, Code, :ensure_loaded, [Billing])
    holder = :erpc.call(other, :erlang, :spawn, [:timer, :sleep, [:infinity]])
    true = :erpc.call(other, Process, :register, [holder, Runtime.Trace])

    # Loads the code there first, which is slow on a busy machine.
    args = %{"mode" => "calls", "module" => "Phantom.DashboardTest.Billing"}
    {:error, _running} = :erpc.call(other, Runtime, :trace, [args])

    view = open("/runtime/trace?node=all")
    assert has_element?(view, "header .meta", "A trace is running on #{other}")
    run_trace(view, "calls", "Phantom.DashboardTest.Billing")
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", to_string(node()))
    assert has_element?(view, "[role=alert]", "#{other}: A trace is already running")
  end

  test "says when a node doesn't answer" do
    {os_pid, stuck} = Peer.start_stuck(:dashboard_trace_stuck)
    on_exit(fn -> Peer.kill(os_pid, stuck) end)

    view = open("/hosting/trace?node=#{stuck}")
    assert has_element?(view, "[role=alert]", "#{stuck} timed out after 1 s.")
    run_trace(view, "calls", "Phantom.DashboardTest.Billing")
    assert has_element?(view, "[role=alert]", "It timed out.")
  end
end
