defmodule Phantom.Dashboard.TraceTest do
  # Not async: a node runs one trace at a time.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Trace
  alias Phantom.DashboardTest.Billing
  alias Phantom.DashboardTest.Checkout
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

  defp run_trace(view, mode, target, fields \\ %{}) do
    params = Map.merge(%{"mode" => mode, "target" => target}, fields)
    view |> element("form.start") |> render_change(%{"mode" => mode})
    view |> element("form.start") |> render_submit(params)
    render_async(view, @timeout)
    view
  end

  defp rows(view) do
    for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("tbody tr") do
      row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end
  end

  defp number(text), do: text |> String.replace(",", "") |> String.to_integer()

  # Calls a GenServer named MyApp.Billing again and again, and returns who does.
  defp busy_billing do
    start_supervised!({Billing, MyApp.Billing})
    Traffic.repeat(fn -> Billing.charge(MyApp.Billing) end)
  end

  test "is off, and starts nothing, until the router turns tracing on" do
    start_supervised!({Billing, MyApp.Billing})
    view = open("/hurried/trace")

    assert has_element?(view, "nav button[popovertarget=unavailable-trace]", "Trace")
    assert has_element?(view, "#unavailable-trace b", "Trace is off")
    assert has_element?(view, "main", "tracing: true")
    refute has_element?(view, "form.start")

    # Whoever can open the page can send what its form would.
    view
    |> with_target("main > div")
    |> render_submit("start_trace", %{
      "mode" => "calls",
      "target" => "Phantom.DashboardTest.Billing"
    })

    render_async(view, @timeout)

    refute has_element?(view, "main h2")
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

  test "times each call to a module's functions" do
    busy_billing()
    server = start_supervised!({Billing, MyApp.Stuck}, id: :stuck)
    :sys.suspend(server)
    Traffic.repeat(fn -> spawn(fn -> Billing.charge(MyApp.Stuck) end) end)

    view = run_trace(open_with_traffic(), "durations", "Phantom.DashboardTest.Billing")

    assert has_element?(
             view,
             "h2",
             ~r/How long calls to Phantom.DashboardTest.Billing take\s+300 ms from/
           )

    for title <- ["Function", "Calls", "p50", "p95", "Max", "Not finished"],
        do: assert(has_element?(view, "th", title))

    assert has_element?(view, "th[aria-sort=descending]", "p95")
    assert has_element?(view, "p", "A call that did not finish during the trace has no time.")

    assert [_, calls, p50, p95, max, unfinished] =
             Enum.find(rows(view), &(hd(&1) =~ "Billing.charge/1"))

    assert number(calls) > number(unfinished)
    assert number(unfinished) > 0
    for time <- [p50, p95, max], do: assert(time =~ ~r/^[\d.]+ (µs|ms)$/)
    refute render(view) =~ "secret"
  end

  test "has no time for a function whose calls didn't finish" do
    server = start_supervised!({Billing, MyApp.Stuck})
    :sys.suspend(server)
    Traffic.repeat(fn -> spawn(fn -> Billing.charge(MyApp.Stuck) end) end)
    view = run_trace(open_with_traffic(), "durations", "Phantom.DashboardTest.Billing")
    assert [[_charge, calls, "–", "–", "–", calls]] = rows(view)
  end

  describe "the calls of a module's functions, one by one" do
    @module "Phantom.DashboardTest.Checkout"
    @only "Only the functions of Phantom.DashboardTest.Checkout appear. " <>
            "Time in other functions counts for the function that called them."

    test "are a sequence, each below its caller" do
      Traffic.repeat(fn -> Checkout.run("s3cr3t card") end)
      view = open_with_traffic() |> run_trace("durations", @module) |> show("sequence")

      for title <- ["Function", "Called by", "Process", "Started", "Time", "When it ran"],
          do: assert(has_element?(view, "th", title))

      assert has_element?(view, "p", @only)
      # The first can be of a call that began before the trace.
      assert [run, quoted, slept, charged, slept_too] =
               view |> rows() |> Enum.drop_while(&(hd(&1) != "run/1")) |> Enum.take(5)

      assert ["run/1", "–", "#PID<" <> _, _started, run_time, ""] = run
      assert ["quote_for/1", "run/1", "", _, quote_time, ""] = quoted
      assert ["sleep/1", "quote_for/1", "", _, _, ""] = slept
      assert ["charge/1", "run/1", "", _, charge_time, ""] = charged
      assert ["sleep/1", "charge/1", "", _, _, ""] = slept_too

      assert ms(quote_time) >= 10
      assert ms(charge_time) >= 30
      assert ms(run_time) >= 40
      refute_secrets_or_styles(view)
    end

    test "are a flame graph, as wide as their time" do
      Traffic.repeat(fn -> Checkout.run("s3cr3t card") end)
      view = open_with_traffic() |> run_trace("durations", @module) |> show("flame")
      assert has_element?(view, "p", @only)
      assert has_element?(view, "svg.flame[role=img][aria-label='Flame graph of #{@module}']")

      bars = bars(view)
      assert {0, run_x, run_width, run} = bars["run/1"]
      assert run =~ ~r/^run\/1: \d+ calls?, .+ in all/
      assert {24, quote_x, quote_width, quoted} = bars["quote_for/1"]
      assert quoted =~ ~r/^quote_for\/1, called by run\/1: /
      assert {24, charge_x, charge_width, _charged} = bars["charge/1"]

      assert quote_width < charge_width
      assert quote_x >= run_x
      assert charge_x >= quote_x + quote_width - 0.01
      assert charge_x + charge_width <= run_x + run_width + 0.01
      refute_secrets_or_styles(view)
    end

    test "have no time when they didn't finish" do
      Traffic.repeat(fn -> spawn(fn -> Checkout.wait("s3cr3t card") end) end)
      view = open_with_traffic() |> run_trace("durations", @module) |> show("sequence")

      assert ["wait/1", "–", _pid, _started, "–", "Not finished"] =
               Enum.find(rows(view), &(hd(&1) == "wait/1"))

      show(view, "flame")

      assert has_element?(
               view,
               "svg.flame .untimed title",
               ~r/^wait\/1: \d+ calls?, not finished$/
             )

      refute has_element?(view, "svg.flame .untimed text", ~r/wait\/1 ·/)
    end

    test "say so when no bar can be drawn" do
      server = start_supervised!({Billing, MyApp.Stuck})
      :sys.suspend(server)
      Traffic.repeat(fn -> spawn(fn -> Billing.charge(MyApp.Stuck) end) end)
      view = open_with_traffic() |> run_trace("durations", "Phantom.DashboardTest.Billing")
      show(view, "flame")
      refute has_element?(view, "svg.flame")
      assert has_element?(view, "p", ~r/[\d,]+ calls? that did not finish (has|have) no bar\./)
      assert has_element?(view, "p", "No call has a time to draw.")
    end

    test "are cut, and the page says so" do
      Traffic.repeat(fn -> Checkout.countdown(20) end)
      opts = [max_window_ms: 5_000, max_events: 400, max_rows: 7]
      session = %{"page" => Trace, "runtime_opts" => opts}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      render_async(view, @timeout)

      view |> run_trace("durations", @module) |> show("sequence")
      assert has_element?(view, "li", "Stopped after 400 events.")
      assert has_element?(view, "p", ~r/Showing 7 of \d+\./)
      assert length(rows(view)) == 7

      show(view, "flame")
      assert has_element?(view, "li", "Stopped after 400 events.")
      assert has_element?(view, "p", ~r/Showing the 7 widest bars of \d+\./)

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("svg.flame svg")
             |> Enum.count() == 7
    end

    test "are of a trace of how long calls take, and keep their view for the next one" do
      Traffic.repeat(fn -> Checkout.run("s3cr3t card") end)
      view = open_with_traffic() |> run_trace("calls", @module)
      refute has_element?(view, "button", "Call sequence")

      run_trace(view, "durations", @module)
      assert has_element?(view, "button[aria-pressed=true]", "Functions")
      show(view, "sequence")
      assert has_element?(view, "button[aria-pressed=true]", "Call sequence")
      run_trace(view, "durations", @module)
      assert has_element?(view, "th", "Called by")
      view |> show("functions")
      assert has_element?(view, "th", "p95")
    end

    test "are apart for each node" do
      {peer, other} = Peer.start(:dashboard_trace_calls)
      on_exit(fn -> Peer.stop(peer, other) end)
      {:module, Checkout} = :erpc.call(other, Code, :ensure_loaded, [Checkout])
      # Loads the code there first, which is slow on a busy machine.
      {:ok, _} =
        :erpc.call(other, Runtime, :trace, [
          %{"mode" => "durations", "module" => @module, "window_ms" => 1}
        ])

      Traffic.repeat(fn -> Checkout.run("s3cr3t card") end)

      session = %{"page" => Trace, "runtime_opts" => [max_window_ms: 300]}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      render_async(view, @timeout)
      view |> element("#page-nodes") |> render_change(%{"node" => "all"})
      render_async(view, @timeout)
      view |> run_trace("durations", @module) |> show("sequence")
      assert has_element?(view, "h3", to_string(node()))
      refute has_element?(view, "h3", to_string(other))
      show(view, "flame")
      assert has_element?(view, "h3", to_string(node()))
    end
  end

  defp show(view, name) do
    view |> element("button[phx-value-view=#{name}]") |> render_click()
    view
  end

  defp ms(time) do
    [number, unit] = Regex.run(~r/^([\d.]+) (µs|ms|s)$/, time, capture: :all_but_first)
    {number, ""} = Float.parse(number)
    number * %{"µs" => 0.001, "ms" => 1, "s" => 1_000}[unit]
  end

  # The widest bar of each function: its top, x, width and title.
  defp bars(view) do
    for bar <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("svg.flame svg"),
        reduce: %{} do
      bars ->
        [title] = bar |> LazyHTML.query("title") |> Enum.map(&LazyHTML.text/1)
        [x, width] = for name <- ["x", "width"], do: percent(bar, name)
        [y] = LazyHTML.attribute(bar, "y")
        [function] = Regex.run(~r/^[^:,]+/, title)
        Map.put_new(bars, function, {String.to_integer(y), x, width, title})
    end
  end

  defp percent(bar, name) do
    [value] = LazyHTML.attribute(bar, name)
    {number, "%"} = Float.parse(value)
    number
  end

  # A policy of `default-src 'self'` blocks style attributes and scripts in the page.
  defp refute_secrets_or_styles(view) do
    html = render(view)
    refute html =~ ~r/s3cr3t|secret/
    refute html =~ ~r/\sstyle=|<script|<style|\son\w+=/
  end

  test "times the calls of one process alone" do
    busy_billing()
    view = open_with_traffic()
    refute has_element?(view, "label", "Process, if only one")

    run_trace(view, "durations", "Phantom.DashboardTest.Billing", %{
      "process" => " MyApp.Billing "
    })

    assert has_element?(view, "label", "Process, if only one")

    assert has_element?(
             view,
             "h2",
             "How long calls to Phantom.DashboardTest.Billing take in MyApp.Billing"
           )

    # The caller's `charge/1` is in another process.
    assert [["Phantom.DashboardTest.Billing.handle_call/3" | _]] = rows(view)
  end

  test "says what to pick when a module is too busy to time" do
    for _ <- 1..4 do
      Traffic.repeat(fn ->
        for _ <- 1..100_000, do: Billing.handle_call({:charge, :secret}, self(), nil)
      end)
    end

    view = run_trace(open_with_traffic(), "durations", "Phantom.DashboardTest.Billing")

    assert has_element?(
             view,
             "[role=alert]",
             "gets more than 100,000 calls a second. Pick one process with fewer calls"
           )

    refute has_element?(view, "table")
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
    run_trace(view, "durations", " ")
    assert has_element?(view, "[role=alert]", "Name a module.")
    run_trace(view, "durations", "Agent", %{"process" => "MyApp.NoSuchProcess"})
    assert has_element?(view, "[role=alert]", "MyApp.NoSuchProcess")
    run_trace(view, "exits", "")
    assert has_element?(view, "[role=alert]", "Name a process, or give its pid.")
  end

  test "ignores a form that its page can't send" do
    view = open()
    view |> element("form.start") |> render_change(%{"target" => "Phantom.DashboardTest.Billing"})

    for params <- [
          %{"mode" => "bogus", "target" => "Phantom.DashboardTest.Billing"},
          %{"mode" => ["calls"], "target" => "Phantom.DashboardTest.Billing"},
          %{"mode" => "calls", "target" => %{"a" => "b"}},
          %{"mode" => "durations", "target" => "", "process" => %{"a" => "b"}}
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
