defmodule Phantom.Dashboard.SessionTraceTest do
  # Uses the application's own history and sessions, and starts nodes, which every node
  # picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.Dashboard.SessionTrace
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCP
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Sessions

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @at DateTime.to_unix(~U[2026-12-23 14:00:00.000Z], :microsecond)
  @session "019b4c1e-7a10-7000-8000-000018ec759d"
  @trace "0af7651916cd43dd8448eb211c80319c"
  @other_trace "4bf92f3577b34da6a3ce929d0e0e4736"

  setup do
    History.trim(0)
    Sessions.clear()

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
      Sessions.clear()
    end)
  end

  # Answered `ms` after 14:00:00, a millisecond after it was received.
  defp call(ms, attrs \\ []) do
    Map.merge(
      %{
        at: @at + (ms + 1) * 1_000,
        method: "tools/call",
        name: "refund_order",
        params: %{"name" => "refund_order", "arguments" => %{"order_id" => "ord_4192"}},
        request_size: 64,
        response_size: 96,
        duration_us: 1_000,
        outcome: :ok,
        error_code: nil,
        session_id: @session,
        client_name: "acme-support",
        client_version: "2.3.0",
        protocol_version: "2025-11-25",
        trace_id: @trace,
        span_id: "2f6e91d8c05b7a34",
        parent_span_id: "b9c7c989f97918e1",
        trace_origin: :client
      },
      Map.new(attrs)
    )
  end

  defp record(ms, attrs \\ []), do: :ok = ms |> call(attrs) |> History.record()

  defp open(path \\ "/runtime/session-trace") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp open_id(id), do: find(open(), id)

  defp find(view, id) do
    view |> element("#session-trace-find") |> render_submit(%{"session_or_trace_id" => id})
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
    view
  end

  defp open_call(view, time), do: click(view, "#session-trace-calls button.row", time)

  defp open_call(view, time, name) do
    [id] =
      for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("tbody"),
          text = LazyHTML.text(row),
          text =~ time and text =~ name,
          id <- row |> LazyHTML.query("button.row") |> LazyHTML.attribute("phx-value-call"),
          do: id

    view |> element("button.row[phx-value-call='#{id}']") |> render_click()
    view
  end

  defp texts(view, selector) do
    for node <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        do: node |> LazyHTML.to_tree() |> words() |> Enum.join(" ")
  end

  # Each element's text apart, as LazyHTML.text/1 runs a row's cells together.
  defp words({_tag, _attributes, children}), do: words(children)

  defp words([number, {"span", [{"class", "unit"}], unit} | nodes]) when is_binary(number),
    do: String.split(number <> Enum.join(unit)) ++ words(nodes)

  defp words(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &words/1)
  defp words({:comment, _comment}), do: []
  defp words(text), do: String.split(text)

  defp ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#session-trace-calls button.row")
    |> LazyHTML.attribute("phx-value-call")
  end

  defp names(rows), do: Enum.map(rows, &(&1 |> String.split() |> Enum.at(2)))
  defp rows(view), do: texts(view, "#session-trace-calls tbody tr:not(.more)")
  defp facts(view), do: texts(view, "#session-trace-session > div")

  defp box(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#session-trace-find input")
    |> LazyHTML.attribute("value")
  end

  defp source(view) do
    [source] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#session-trace-diagram")
      |> LazyHTML.attribute("data-source")

    String.split(source, "\n", trim: true)
  end

  describe "a session's calls" do
    test "are listed in the order they were received, each with its trace and span ID" do
      # Received first, and answered last.
      record(900, duration_us: 900_000, name: "slow")
      record(100, trace_id: @other_trace, span_id: "53995c3f42cd8ad8")

      record(200,
        method: "resources/read",
        name: "myapp://orders/{id}",
        trace_id: String.duplicate("5d", 16),
        trace_origin: :generated
      )

      record(300, session_id: "another", name: "not this session's")
      record(400, method: "notifications/tasks", name: nil)

      view = open_id(@session)
      assert has_element?(view, "#session-trace header", "3 calls")

      assert [
               "2026-12-23 14:00:00.001 slow tools/call OK 900 ms #{node()} 0af76519 2f6e91d8",
               "2026-12-23 14:00:00.100 refund_order tools/call OK 1 ms #{node()} 4bf92f35 53995c3f",
               "2026-12-23 14:00:00.200 myapp://orders/{id} resources/read OK 1 ms #{node()} " <>
                 "5d5d5d5d by Phantom 2f6e91d8"
             ] == rows(view)
    end

    test "are found by the whole ID or its last 8 characters" do
      record(0)

      for id <- [@session, " #{@session}\n", "18ec759d", "…18ec759d"] do
        assert [_call] = rows(open_id(id))
      end

      assert rows(open_id("ec759d")) == []
      assert rows(open_id("another-18ec759d")) == []
    end

    test "are found by an ID that the client made up, however short" do
      record(0, session_id: "s1")
      record(0, session_id: "short-id")
      assert [_call] = rows(open_id("s1"))
      assert [_call] = rows(open_id("short-id"))
    end

    test "aren't mixed when several sessions' IDs end the same" do
      record(0, session_id: "one-18ec759d")
      record(1, session_id: "two-18ec759d")

      view = open_id("18ec759d")
      assert has_element?(view, "#session-trace", "2 sessions have an ID that ends in this.")
      assert rows(view) == [] and facts(view) == []

      view = open_id("one-18ec759d")
      assert [_call] = rows(view)
      refute has_element?(view, "#session-trace", "ends in this")
    end

    test "show the latest 20, and 20 others on request" do
      # All received in the same microsecond, five at a time.
      for n <- 1..45, do: record(div(n - 1, 5), name: "tool-#{n}", span_id: "span-#{n + 10}")

      view = open_id(@session)
      assert has_element?(view, "#session-trace header", "Last 20 of 45 calls")
      latest = rows(view)
      assert ["tool-26" | _] = names(latest)
      refute has_element?(view, "#session-trace button", "Show later calls")
      open_call(view, "14:00:00.008", "tool-45")
      assert has_element?(view, ".more")

      click(view, "#session-trace button", "Show earlier calls")
      assert has_element?(view, "#session-trace header", "Calls 6–25 of 45")
      earlier = rows(view)
      refute has_element?(view, ".more")

      # One that comes in meanwhile doesn't move them.
      record(100, name: "tool-46")
      click(view, "#session-trace button", "Refresh")
      assert has_element?(view, "#session-trace header", "Calls 6–25 of 46")
      assert rows(view) == earlier

      click(view, "#session-trace button", "Show earlier calls")
      assert has_element?(view, "#session-trace header", "Calls 1–5 of 46")
      refute has_element?(view, "#session-trace button", "Show earlier calls")
      earliest = rows(view)
      assert names(earliest ++ earlier ++ latest) == for(n <- 1..45, do: "tool-#{n}")

      click(view, "#session-trace button", "Show later calls")
      assert rows(view) == earlier

      # Another ID starts over.
      for n <- 1..25, do: record(n, session_id: "another-session")
      find(view, "another-session")
      assert has_element?(view, "#session-trace header", "Last 20 of 25 calls")
    end

    test "that tie are each shown once" do
      # Requests that share OpenTelemetry's span, and calls that nothing tells apart.
      for n <- 1..15, do: record(0, name: "tool-#{n}")
      for _n <- 1..15, do: record(0, name: "same")
      for _n <- 1..15, do: record(0, name: nil, method: "tools/list", kind: :request)

      view = open_id(@session)
      latest = rows(view)
      ids = ids(view)
      click(view, "#session-trace button", "Show earlier calls")
      earlier = rows(view)
      ids = ids ++ ids(view)
      click(view, "#session-trace button", "Show earlier calls")
      earliest = rows(view)
      ids = ids ++ ids(view)

      assert Enum.map([latest, earlier, earliest], &length/1) == [20, 20, 5]
      assert length(Enum.uniq(ids)) == 45
      all = earliest ++ earlier ++ latest
      assert Enum.count(all, &(&1 =~ " same ")) == 15
      assert Enum.count(all, &(&1 =~ " tools/list ")) == 15
      for n <- 1..15, do: assert(Enum.count(all, &(&1 =~ " tool-#{n} ")) == 1)
    end

    test "say so when the history drops the ones being shown" do
      for n <- 1..45, do: record(n)
      view = click(open_id(@session), "#session-trace button", "Show earlier calls")
      History.trim(10)
      click(view, "#session-trace button", "Refresh")
      assert has_element?(view, "#session-trace", "The history has dropped these calls.")
      click(view, "#session-trace button", "Show later calls")
      assert length(rows(view)) == 10
    end
  end

  describe "a whole session ID, which lets someone act as that client," do
    test "is never on the page or in its address" do
      record(0)
      view = open_id(@session)
      assert_patch(view, "/runtime/session-trace")
      assert box(view) == ["…18ec759d"]
      open_call(view, "14:00:00.000")
      refute render(view) =~ @session
    end

    test "isn't in the address when it's too short to cut, and still finds its calls" do
      record(0, session_id: "s1")
      assert box(open_id("a-client")) == ["…"]
      view = open_id("s1")
      assert_patch(view, "/runtime/session-trace")
      assert box(view) == ["…"]
      assert [_call] = rows(view)

      view |> element("#session-trace-nodes") |> render_change(%{"node" => to_string(node())})
      render_async(view, @timeout)
      assert [_call] = rows(view)
    end

    test "isn't shown or in the address when it looks like a trace ID or an ending" do
      for id <- ["deadbeef", String.duplicate("deadbeef", 4)] do
        record(0, session_id: id)

        for view <- [open_id(id), open_id("  #{id}")] do
          assert_patch(view, "/runtime/session-trace")
          assert [_call] = rows(view)
          view |> element("#session-trace-nodes") |> render_change(%{"node" => "all"})
          render_async(view, @timeout)
          assert_patch(view, "/runtime/session-trace?node=all")
          refute render(view) =~ id
          refute render(find(view, box(view) |> hd())) =~ id
        end
      end

      # Nothing says what this one is.
      unknown = String.duplicate("cafebabe", 4)
      view = open_id(unknown)
      assert has_element?(view, "#session-trace", "No calls with this ID.")
      refute render(view) =~ unknown
    end

    test "isn't in the address when a whole one was put there" do
      record(0)
      view = open("/runtime/session-trace?session=#{@session}")
      assert [_call] = rows(view)
      refute render(view) =~ @session
      view |> element("#session-trace-nodes") |> render_change(%{"node" => "all"})
      assert_patch(view, "/runtime/session-trace?node=all&session=18ec759d")
    end

    test "isn't logged" do
      record(0)
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)
      log = ExUnit.CaptureLog.capture_log(fn -> assert [_call] = rows(open_id(@session)) end)
      refute log =~ @session
    end

    test "is still what's looked for when its shown end is sent again" do
      record(0, session_id: "one-18ec759d")
      record(1, session_id: "two-18ec759d")
      view = "one-18ec759d" |> open_id() |> find("…18ec759d")
      assert [_call] = rows(view)
    end
  end

  describe "a session's other requests" do
    test "are among its calls, without their params" do
      request = &record(&1, [kind: :request, name: nil, params: nil] ++ &2)
      request.(0, method: "initialize")
      record(1, [])
      request.(2, method: "tools/list")
      request.(3, method: "tasks/get", task_id: "7f20c1d0-5a10", task_status: :working)

      view = open_id(@session)
      assert has_element?(view, "#session-trace header", "4 calls")

      assert [
               "2026-12-23 14:00:00.000 initialize OK " <> _,
               "2026-12-23 14:00:00.001 refund_order tools/call OK " <> _,
               "2026-12-23 14:00:00.002 tools/list OK " <> _,
               "2026-12-23 14:00:00.003 tasks/get OK, working " <> _
             ] = rows(view)

      open_call(view, "14:00:00.002")
      assert has_element?(view, ".more p", "The params of tools/list aren't stored.")
      refute render(view) =~ "7f20c1d0"
    end

    test "can be recorded for longer or shorter than the calls, which the page says" do
      record(0)
      for n <- 1..1_001, do: record(n, kind: :request, method: "ping", name: nil, params: nil)
      view = open_id(@session)
      assert has_element?(view, "#session-trace header", "Last 20 of 1,001 calls")
      assert has_element?(view, "#session-trace-about", "Each has a limit of its own")
      assert [history] = texts(view, "#session-trace-history li")
      assert history =~ "goes back to 2026-12-23 14:00:00, and isn't recorded now."
    end
  end

  describe "an ID that can be read in several ways" do
    test "is the session's that has exactly that one, before a trace's" do
      record(0, session_id: @trace, trace_id: @other_trace, name: "session's")
      record(1, session_id: "another-session", trace_id: @trace, name: "trace's")

      view = open_id(@trace)
      assert [row] = rows(view)
      assert row =~ "session's"
      refute render(view) =~ @trace

      click(view, "#session-trace button", "Show the trace with this ID")
      assert [row] = rows(view)
      assert row =~ "trace's"
      refute has_element?(view, "#session-trace-session")
      assert box(view) == ["…1c80319c"]
    end

    test "is the session's that has exactly that one, before one that ends in it" do
      record(0, session_id: "18ec759d", name: "exact")
      record(1, name: "ending")

      view = open_id("18ec759d")
      assert [row] = rows(view)
      assert row =~ "exact"
      assert box(view) == ["…"]

      click(view, "#session-trace button", "Show the session whose ID ends in this")
      assert [row] = rows(view)
      assert row =~ "ending"

      assert [row] = "…18ec759d" |> open_id() |> rows()
      assert row =~ "ending"
    end

    test "is only a trace's in a link to one" do
      record(0, session_id: @trace, trace_id: @other_trace)
      record(1, trace_id: @trace, name: "trace's")

      for id <- [@trace, "1c80319c"] do
        view = open("/runtime/session-trace?trace=#{id}")
        assert [row] = rows(view)
        assert row =~ "trace's"
        assert box(view) == ["…1c80319c"]
        refute render(view) =~ @trace

        view |> element("#session-trace-nodes") |> render_change(%{"node" => "all"})
        assert_patch(view, "/runtime/session-trace?node=all&trace=1c80319c")
      end
    end

    test "is shown only by its end where it's a trace's or a span's" do
      span = "00f067aa0ba902b7"
      for id <- [@trace, String.upcase(span)], do: record(0, session_id: id, trace_id: "another")
      record(1, trace_id: @trace, span_id: span, parent_span_id: span)

      view = open_id(@session)
      assert [row] = rows(view)
      assert row =~ "…1c80319c …0ba902b7"
      open_call(view, "14:00:00.001")
      assert [ids] = texts(view, ".more dl")
      assert ids =~ "Trace …1c80319c sent by the client"
      assert ids =~ "Client's span …0ba902b7 This call's span …0ba902b7"
      refute render(view) =~ @trace
      refute render(view) =~ span

      view |> element(".seg button", "Diagram") |> render_click()
      assert Enum.any?(source(view), &(&1 =~ "Trace #8230;1c80319c"))
      refute render(view) =~ @trace
    end

    test "is shown only by its end when it's a live session's" do
      id = Sessions.start(Sessions.id(60, "18ec759d"))
      record(0, session_id: "another-session", trace_id: id)
      view = open_id("another-session")
      open_call(view, "14:00:00.000")
      assert [ids] = texts(view, ".more dl")
      assert ids =~ "Trace …18ec759d"
      refute render(view) =~ id
    end

    test "is several traces' in a link when their IDs end the same" do
      record(0, trace_id: "11111111" <> "0000000000000000" <> "1c80319c")
      record(1, trace_id: @trace)
      view = open("/runtime/session-trace?trace=1c80319c")
      assert has_element?(view, "#session-trace", "2 traces have an ID that ends in this.")
      assert rows(view) == []
    end
  end

  describe "a caller's calls" do
    test "are found over the sessions and traces of a client that keeps none" do
      for ms <- 0..1 do
        record(ms,
          principal: "user:ada",
          session_id: Sessions.id(60, "0000000#{ms}"),
          trace_id: String.duplicate("#{ms}", 32),
          protocol_version: "2026-07-28",
          outcome: :tool_error,
          error_message: "no such order"
        )
      end

      record(2, principal: "user:grace", name: "greet")
      view = open("/runtime/calls")

      id =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#calls-failures button.row")
        |> LazyHTML.attribute("phx-value-failure")
        |> hd()

      view |> element("#calls-failures button[phx-value-failure='#{id}']") |> render_click()
      click(view, ".more dd a", "acme-support, user:ada")
      assert "/runtime/session-trace?caller=" <> _ = assert_patch(view)

      assert length(rows(view)) == 2
      assert facts(view) == ["Caller acme-support, user:ada", "Calls 2"]
      assert box(view) == []
      open_call(view, ".001")
      assert has_element?(view, ".more pre", "no such order")
    end

    test "say when there are none" do
      record(0, principal: "user:ada")
      view = open("/runtime/session-trace?caller=0123456789abcdef")
      assert has_element?(view, "#session-trace", "No calls from this caller")
    end
  end

  describe "calls with a trace ID" do
    test "are found over the sessions of a client that has one for each request" do
      for {ms, session} <- [{0, "session-one"}, {10, "session-two"}, {20, "session-three"}],
          do: record(ms, session_id: session, protocol_version: "2026-07-28")

      record(30, trace_id: @other_trace)

      view = open_id(@trace)
      assert_patch(view, "/runtime/session-trace")
      assert box(view) == [@trace]
      assert has_element?(view, "#session-trace header", "3 calls")

      assert [first, _second, _third] = rows(view)
      assert first == "2026-12-23 14:00:00.000 refund_order tools/call OK 1 ms #{node()} 2f6e91d8"
      assert facts(view) == []
      assert length(rows(open_id(String.upcase(@trace)))) == 3
    end
  end

  describe "an outcome" do
    test "is in the row, in red when the call failed" do
      record(0, outcome: :jsonrpc_error, error_code: -32602)
      record(1, outcome: :tool_error)
      record(2, outcome: :exception, error_code: -32603, error_class: "MyApp.GatewayError")
      record(3, outcome: :cancelled)
      record(4, task_id: "7f20c1d0-5a10", task_status: :working)
      :ok = 5 |> call() |> Map.delete(:outcome) |> History.record()

      view = open_id(@session)

      assert texts(view, "#session-trace-calls td.hot") == [
               "-32602 Invalid params",
               "Tool error",
               "Exception"
             ]

      rows = rows(view)
      assert Enum.at(rows, 3) =~ " Cancelled 1 ms"
      assert Enum.at(rows, 4) =~ " OK, started a task 1 ms"
      assert Enum.at(rows, 5) =~ " – 1 ms"
    end

    test "of a call that asked the client a question is its own, and not a failure" do
      record(0, outcome: :input_required)
      record(1, [])

      view = open_id(@session)
      assert [asked, _answered] = rows(view)
      assert asked =~ "refund_order tools/call Asked the client a question 1 ms"
      assert texts(view, "#session-trace-calls td.hot") == []

      open_call(view, "14:00:00.000")
      assert has_element?(view, ".more", "The client answers in a later call.")

      view |> element(".seg button", "Diagram") |> render_click()
      source = source(view)
      assert " N0-->>C: Asked the client a question, 1 ms" in source
      refute Enum.any?(source, &(&1 =~ "--x"))
      assert has_element?(view, "#session-trace-diagram[data-label*='None failed']")
    end
  end

  describe "a call" do
    test "opens to its IDs, request and response, and closes" do
      record(0, trace_id: @trace)
      view = @session |> open_id() |> open_call("14:00:00.000")

      assert [ids] = texts(view, ".more dl")
      assert ids =~ "Trace #{@trace} sent by the client"
      assert ids =~ "Client's span b9c7c989f97918e1"
      assert ids =~ "This call's span 2f6e91d8c05b7a34"

      assert has_element?(view, ".more h3", "Request, 64 bytes")
      assert [request] = texts(view, ".more pre")
      assert request =~ ~s("order_id": "ord_4192")
      assert has_element?(view, ".more p", "OK, 96 bytes.")

      open_call(view, "14:00:00.000")
      refute has_element?(view, ".more")
    end

    test "says what the client got when it failed" do
      record(0, outcome: :jsonrpc_error, error_code: -32602, response_size: 2_048)
      record(1, outcome: :tool_error)

      record(2,
        outcome: :exception,
        error_code: -32603,
        response_size: nil,
        error_class: "MyApp.GatewayError",
        stacktrace: [%{module: MyApp.Gone, function: :refund, arity: 2, file: nil, line: nil}]
      )

      view = open_id(@session)
      for ms <- 0..2, do: open_call(view, "14:00:00.00#{ms}")

      assert has_element?(view, ".more p", "JSON-RPC error -32602 Invalid params, 2.0 KB.")
      assert has_element?(view, ".more p", "The tool answered with an error, 96 bytes.")
      assert has_element?(view, ".more p", "The client got -32603 Internal error.")
      assert "** (MyApp.GatewayError) MyApp.Gone.refund/2" in texts(view, ".more pre")
    end

    test "says that its trace ID is Phantom's own only when nothing else had one" do
      for {origin, words, span} <- [
            {:client, "sent by the client", "b9c7c989f97918e1"},
            {:opentelemetry, "from OpenTelemetry", nil},
            {:generated, "made by Phantom, so your tracing tool doesn't know it", nil}
          ] do
        History.trim(0)
        record(0, trace_origin: origin, parent_span_id: span)
        view = @session |> open_id() |> open_call("14:00:00.000")

        assert [ids] = texts(view, ".more dl")
        assert ids =~ "Trace #{@trace} #{words} Client's span #{span || "The client sent none"} "
        assert ids =~ "made by Phantom" == (origin == :generated)
        assert [row] = rows(view)
        assert row =~ "by Phantom" == (origin == :generated)

        assert has_element?(
                 view,
                 "#session-trace-about",
                 "Phantom makes a trace ID only when neither the client nor OpenTelemetry has one"
               )
      end
    end

    test "has dashes for what an application recorded without" do
      :ok = History.record(%{at: @at, method: "tools/call", name: nil, session_id: @session})
      view = open_id(@session)
      assert [row] = rows(view)
      assert row == "2026-12-23 14:00:00.000 tools/call – – #{node()} – –"
      open_call(view, "14:00:00.000")
      assert has_element?(view, ".more", "It wasn't recorded.")
    end
  end

  describe "the session" do
    test "has its client, age and calls above them" do
      id = Sessions.id(41 * 60 + 30, "18ec759d")
      record(0, session_id: id)

      assert facts(open_id(id)) == [
               "Client acme-support 2.3.0",
               "Protocol 2025-11-25",
               "Age 41m",
               "Calls 1"
             ]
    end

    test "has no age when Phantom didn't make its ID, though it can look like one" do
      for id <- ~w[a-client-made-this-one -fffffff-ffff-7000-8000-000000000001
                   019b4c1e-7a10-7000-8000-not-hex00002] do
        record(0, session_id: id)
        facts = facts(open_id(id))
        assert "Client acme-support 2.3.0" in facts
        refute Enum.any?(facts, &String.starts_with?(&1, "Age"))
      end
    end

    test "isn't found without calls in the history, though Phantom knows it" do
      id = Sessions.start(Sessions.id(60, "18ec759d"))
      pid = Sessions.open_stream(id)
      on_exit(fn -> Process.exit(pid, :kill) end)
      start_supervised!(Recorder)
      view = open_id(id)
      assert facts(view) == []
      assert has_element?(view, "#session-trace", "No calls with this ID.")
    end

    test "is that of the mcp-session-id a 2026-07-28 client sends" do
      Phantom.Cache.register(MCPRouter)
      start_supervised!(Recorder)

      for {id, sent} <- [{"1", @session}, {"2", @session}, {"3", nil}] do
        MCP.modern(id, "tools/call", MCP.tool("echo"), mcp_session_id: sent)
        assert_receive {:conn, _conn}, @timeout
      end

      :sys.get_state(Recorder)

      for id <- [@session, "18ec759d"] do
        view = open_id(id)
        assert ["tools/call", "tools/call"] = names(rows(view))
        assert "Protocol 2026-07-28" in facts(view)
        refute render(view) =~ @session
      end
    end
  end

  describe "the diagram" do
    test "has who called which node, by trace, and which calls failed" do
      record(0, trace_id: @other_trace, method: "prompts/get", name: "greet")
      record(1, trace_id: @other_trace, outcome: :jsonrpc_error, error_code: -32602)
      record(2, trace_origin: :generated, outcome: :exception, error_class: "MyApp.GatewayError")

      view = open_id(@session)
      view |> element(".seg button", "Diagram") |> render_click()

      assert source(view) == [
               "sequenceDiagram",
               " participant C as acme-support 2.3.0",
               " participant N0 as #{String.replace(to_string(node()), "@", "#64;")}",
               " Note over C,N0: Trace 4bf92f35",
               " C->>N0: prompts/get greet",
               " N0-->>C: OK, 1 ms",
               " C->>N0: tools/call refund_order",
               " N0--xC: -32602 Invalid params, 1 ms",
               " Note over C,N0: Trace 0af76519, made by Phantom",
               " C->>N0: tools/call refund_order",
               " N0--xC: GatewayError, 1 ms"
             ]

      label = "The 3 calls in order. 2 failed: refund_order with -32602 Invalid params"
      assert has_element?(view, "#session-trace-diagram[data-label^='#{label}']")
      refute has_element?(view, "#session-trace-calls")
    end

    test "isn't offered where nothing serves the script that draws it" do
      session = %{"page" => SessionTrace}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      refute has_element?(view, ".seg button", "Diagram")
    end
  end

  # Phantom logs what handlers raise.
  @tag :capture_log
  test "a field marked redact: true never appears" do
    Phantom.Cache.register(MCPRouter)
    start_supervised!(Recorder)

    args = %{"token" => "s3cret", "region" => "eu"}
    meta = %{"traceparent" => "00-#{@trace}-b7ad6b7169203331-01"}

    for tool <- ["secret", "secret_boom"] do
      MCP.modern(tool, "tools/call", MCP.tool(tool, args), meta: meta)
      assert_receive {:conn, _conn}, @timeout
    end

    :sys.get_state(Recorder)
    view = open_id(@trace)

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#session-trace-calls button.row")
      |> LazyHTML.attribute("phx-value-call")

    assert [_secret, _secret_boom] = ids

    for id <- ids, do: view |> element("button.row[phx-value-call='#{id}']") |> render_click()
    assert length(texts(view, ".more pre mark")) == 2
    assert has_element?(view, ".more pre", ~s("region": "eu"))
    refute render(view) =~ "s3cret"

    view |> element(".seg button", "Diagram") |> render_click()
    refute render(view) =~ "s3cret"
  end

  test "has no calls of the ID before while another's are read, and then focuses the box" do
    record(0)
    view = open("/runtime/session-trace?session=18ec759d")
    refute has_element?(view, "#session-trace-find input[phx-mounted]")

    form = element(view, "#session-trace-find")

    page =
      form |> render_submit(%{"session_or_trace_id" => @other_trace}) |> LazyHTML.from_fragment()

    assert page |> LazyHTML.query("#session-trace-calls") |> Enum.empty?()
    assert page |> LazyHTML.query("#session-trace-find") |> Enum.empty?()

    render_async(view, @timeout)
    assert has_element?(view, "#session-trace", "No calls with this ID.")
    assert has_element?(view, "#session-trace-find input[phx-mounted*=focus]")
  end

  describe "without calls to show" do
    test "says that recording is off, and how to turn it on" do
      view = open()
      assert has_element?(view, "#session-trace", "Phantom isn't recording calls.")
      assert has_element?(view, "#session-trace pre", "capture: true")
    end

    test "asks for an ID, without a link" do
      start_supervised!(Recorder)
      view = open()

      assert has_element?(
               view,
               "#session-trace p",
               ~r/^\s*Enter a trace ID, a session ID or a session ID's last 8 characters\.\s*$/
             )

      refute has_element?(view, "#session-trace p a")
      assert view |> find("  ") |> has_element?("#session-trace", "Enter a trace ID")
    end

    test "says when no call has the ID" do
      record(0)
      view = open_id("019b4c1e-7a10-7000-8000-0000000000ff")
      assert has_element?(view, "#session-trace", "No calls with this ID.")
      assert has_element?(view, "#session-trace", "The ID may be wrong")
      refute has_element?(view, "#session-trace p a")
      assert length(texts(view, "#session-trace-history li")) == 1
      refute has_element?(view, "#session-trace-session")
    end

    test "ignores a form that its page can't send" do
      start_supervised!(Recorder)
      view = open()

      render_submit(element(view, "#session-trace-find"), %{
        "session_or_trace_id" => %{"a" => "b"}
      })

      assert has_element?(view, "h1", "Session trace")
    end
  end

  describe "links from other pages" do
    test "open a session's calls" do
      id = Sessions.start(Sessions.id(60, "18ec759d"))
      record(0, session_id: id, outcome: :tool_error)

      view = open("/runtime/calls?node=all")
      click(view, "#calls-failures button.row", ":")
      click(view, ".more dd a", "…18ec759d")
      assert_patch(view, "/runtime/session-trace?node=all&session=18ec759d")
      assert [_call] = rows(view)
    end

    test "open a trace's calls when its ID is a session's too, without showing it" do
      record(0, session_id: @trace, trace_id: @other_trace)
      record(1, outcome: :tool_error, name: "trace's")

      view = open("/runtime/calls")
      click(view, "#calls-failures button.row", ":")
      refute render(view) =~ @trace
      click(view, ".more dd a", "…1c80319c")
      assert_patch(view, "/runtime/session-trace?trace=1c80319c")
      assert [row] = rows(view)
      assert row =~ "trace's"
      refute render(view) =~ @trace
    end

    test "open a trace's calls, as a client can keep no session" do
      record(0, outcome: :tool_error, protocol_version: "2026-07-28")
      view = open("/runtime/calls")
      click(view, "#calls-failures button.row", ":")
      click(view, ".more dd a", @trace)
      assert_patch(view, "/runtime/session-trace?trace=1c80319c")
      assert [_call] = rows(view)
      assert box(view) == [@trace]
    end

    test "open the session that a question was asked in" do
      :ok =
        History.record_elicitation(%{
          id: "e1",
          requested_at: System.system_time(:microsecond),
          expires_at: nil,
          outcome: nil,
          mode: :form,
          message: "Which?",
          fields: [],
          name: "refund_order",
          session_id: @session,
          protocol_version: "2025-11-25"
        })

      record(0)
      view = open("/runtime/tasks")
      click(view, "#tasks-waiting a", "…18ec759d")
      assert_patch(view, "/runtime/session-trace?session=18ec759d")
      assert [_call] = rows(view)
    end

    test "aren't there for an ID too short to cut" do
      record(0, session_id: "short-id", outcome: :tool_error, trace_id: nil)
      view = open("/runtime/calls")
      click(view, "#calls-failures button.row", ":")
      assert has_element?(view, ".more dd code", "…")
      refute has_element?(view, ".more dd a:not([href*='caller='])")
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_session_trace)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    defp start_history(node) do
      {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      :ok
    end

    test "puts the calls of all of them in order, unless one is picked", %{other: other} do
      start_history(other)
      record(0, name: "first")
      :ok = :erpc.call(other, History, :record, [call(1, name: "second")])
      record(2, name: "third")

      view = open_id(@session)
      assert has_element?(view, "#session-trace-nodes option[selected][value=all]")
      assert [first, second, third] = rows(view)
      assert first =~ ~r/first .* #{node()}/
      assert second =~ ~r/second .* #{other}/
      assert third =~ ~r/third .* #{node()}/
      assert "Calls 3" in facts(view)
      refute has_element?(view, "#session-trace", "Pick all nodes")

      view |> element(".seg button", "Diagram") |> render_click()
      assert Enum.count(source(view), &(&1 =~ "participant N")) == 2
      assert Enum.any?(source(view), &(&1 =~ "Note over C,N1: Trace"))
      view |> element(".seg button", "Table") |> render_click()

      view |> element("#session-trace-nodes") |> render_change(%{"node" => to_string(other)})
      render_async(view, @timeout)

      assert_patch(view, "/runtime/session-trace?node=#{URI.encode_www_form("#{other}")}")

      assert [second] = rows(view)
      assert second =~ "second"

      assert has_element?(
               view,
               "#session-trace",
               "These are only the calls that #{other} took. Pick all nodes to see any others."
             )
    end

    test "hides a session's ID that another has, also when only one is picked", %{other: other} do
      start_history(other)
      record(0)

      :ok =
        :erpc.call(other, History, :record, [
          call(1, session_id: @trace, trace_id: @other_trace)
        ])

      view = open("/runtime/session-trace?node=#{node()}&session=18ec759d")
      assert [_call] = rows(view)
      open_call(view, "14:00:00.000")
      assert has_element?(view, ".more dl", "…1c80319c")
      refute render(view) =~ @trace
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      record(0)
      view = open_id(@session)
      assert has_element?(view, "#session-trace [role=alert]", "Partial: #{other}: ")
      assert [_call] = rows(view)

      view = open_id("019b4c1e-7a10-7000-8000-0000000000ff")

      assert has_element?(
               view,
               "#session-trace",
               "No calls with this ID on the nodes that answered."
             )
    end
  end

  test "works alone in the host's own LiveView, on all nodes until one is picked" do
    record(0)
    session = %{"page" => SessionTrace}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    assert has_element?(view, "#page-nodes option[selected][value=all]")

    view |> element("#page-find") |> render_submit(%{"session_or_trace_id" => @session})
    html = render_async(view, @timeout)
    assert [_call] = texts(view, "#page-calls tbody tr")
    refute html =~ @session

    view |> element("#page-nodes") |> render_change(%{"node" => to_string(node())})
    render_async(view, @timeout)
    assert [_call] = texts(view, "#page-calls tbody tr")
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()

    assert has_element?(
             view,
             "#session-trace [role=alert]",
             "couldn't read its history: RuntimeError"
           )

    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/session-trace") |> response(403)
  end
end
