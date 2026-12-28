defmodule Phantom.Dashboard.CallsTest do
  # Uses the application's own history, and starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phantom.DashboardTest.MCP, only: [modern: 3, tool: 2]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.Calls
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @at DateTime.to_unix(~U[2026-12-23 14:00:00Z], :microsecond)

  setup do
    History.trim(0)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)
  end

  defp call(attrs) do
    Map.merge(
      %{
        at: @at,
        method: "tools/call",
        name: "refund_order",
        params: %{"name" => "refund_order", "arguments" => %{"order_id" => "ord_4192"}},
        request_size: 64,
        response_size: 96,
        duration_us: 1_000,
        outcome: :ok,
        error_code: nil,
        session_id: "3f0c2a77-18ec759d",
        client_name: "acme-support",
        client_version: "2.3.0",
        protocol_version: "2025-11-25",
        trace_id: "0af7651916cd43dd8448eb211c80319c",
        trace_origin: :client
      },
      Map.new(attrs)
    )
  end

  defp record(attrs), do: :ok = attrs |> call() |> History.record()

  defp record_exception(attrs) do
    [
      outcome: :exception,
      error_code: -32603,
      error_class: "MyApp.Billing.GatewayError",
      stacktrace: [
        %{module: Calls, function: :render, arity: 1, file: "lib/calls.ex", line: 88},
        %{module: MyApp.Gone, function: :refund, arity: 2, file: nil, line: nil}
      ]
    ]
    |> Keyword.merge(attrs)
    |> record()
  end

  defp open(path \\ "/runtime/calls") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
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

  defp rows(view), do: texts(view, "#calls-by-name tbody tr")
  defp failures(view), do: texts(view, "#calls-failures tbody tr:not(.more)")

  describe "the calls" do
    test "are one row per method and name, the ones that fail most first" do
      for _call <- 1..3, do: record(name: "greet")
      for _call <- 1..2, do: record(name: nil, method: "resources/read")
      record(name: "greet", method: "prompts/get")
      for _call <- 1..6, do: record([])
      record(outcome: :jsonrpc_error, error_code: -32602)
      record(outcome: :tool_error)

      view = open()
      assert has_element?(view, "#calls header", "14 calls")

      assert [
               "refund_order tools/call 8 25% 1 1 – 1 ms – – Tool error 2026-12-23 14:00:00",
               "greet tools/call 3 0% – – – 1 ms – – –",
               "resources/read 2 0% – – – 1 ms – – –",
               "greet prompts/get 1 0% – – – 1 ms – – –"
             ] = rows(view)
    end

    test "show a long duration as the Metrics page does" do
      record(duration_us: 2_085_600_000)
      assert [row] = rows(open())
      assert row =~ "34m 46s"
    end

    test "have p95 from 20 calls on, and p99 from 100" do
      for n <- 1..19, do: record(name: "few", duration_us: n * 1_000)
      for n <- 1..20, do: record(name: "some", duration_us: n * 1_000)
      for n <- 1..100, do: record(name: "many", duration_us: n * 100_000)
      record(name: "quick", duration_us: 340)
      record(name: "unmeasured", duration_us: nil)

      rows = rows(open())
      assert "few tools/call 19 0% – – – 10 ms – – –" in rows
      assert "some tools/call 20 0% – – – 10 ms 19 ms – –" in rows
      assert "many tools/call 100 0% – – – 5.0 s 9.5 s 9.9 s –" in rows
      assert "quick tools/call 1 0% – – – 340 µs – – –" in rows
      assert "unmeasured tools/call 1 0% – – – – – – –" in rows
    end

    test "that failed last say how" do
      record(outcome: :jsonrpc_error, error_code: -32602, name: "protocol")
      record(outcome: :jsonrpc_error, error_code: 7, name: "own code")
      record(outcome: :tool_error, name: "tool")
      record_exception(name: "exception")
      record(outcome: :tool_error, name: "exception", at: @at - 1)

      rows = rows(open())
      assert Enum.any?(rows, &(&1 =~ ~r/^protocol .* -32602 Invalid params 2026/))
      assert Enum.any?(rows, &(&1 =~ ~r/^own code .* – 7 2026/))
      assert Enum.any?(rows, &(&1 =~ ~r/^tool .* Tool error 2026/))
      assert Enum.any?(rows, &(&1 =~ ~r/^exception .* GatewayError 2026/))
    end

    test "leave out what isn't a call" do
      record(name: "greet")
      record(method: "notifications/tasks", name: nil)
      record(method: "SendMessage", name: "assistant", outcome: :exception)
      record(method: "a2a/push", name: "hooks.example.com", outcome: :delivery_failed)

      view = open()
      assert ["greet " <> _] = rows(view)
      assert has_element?(view, "#calls", "The only call didn't fail.")
    end

    test "count one that was cancelled, or that an application recorded without an outcome" do
      record(outcome: :cancelled)
      :ok = History.record(%{at: @at, method: "tools/call", name: "refund_order"})
      assert ["refund_order tools/call 2 0% " <> _] = rows(open())
    end

    test "are shown 100 at a time, and every one can be reached" do
      for n <- 1..201, do: record(name: "tool #{n}")
      record(outcome: :tool_error, name: "fails")
      names = fn view -> texts(view, "#calls-by-name tbody code") end

      view = open()
      first = names.(view)
      assert length(first) == 100
      assert hd(first) == "fails"
      assert has_element?(view, "#calls-rows", "Showing 1–100 of 202 tools, prompts and")
      assert has_element?(view, "#calls-rows button[disabled]", "Previous")

      click(view, "#calls-rows button", "Next")
      second = names.(view)
      assert has_element?(view, "#calls-rows", "Showing 101–200 of 202")

      click(view, "#calls-rows button", "Next")
      third = names.(view)
      assert has_element?(view, "#calls-rows", "Showing 201–202 of 202")
      assert has_element?(view, "#calls-rows button[disabled]", "Next")

      assert Enum.sort(first ++ second ++ third) ==
               Enum.sort(["fails" | for(n <- 1..201, do: "tool #{n}")])

      click(view, "#calls-rows button", "Previous")
      assert names.(view) == second

      # With fewer rows than before, there's no such page to stay on.
      click(view, "#calls-rows button", "Next")
      History.trim(101)
      click(view, "#calls header button", "Refresh")
      assert has_element?(view, "#calls-rows", "Showing 101–101 of 101")

      History.trim(50)
      click(view, "#calls header button", "Refresh")
      assert length(rows(view)) == 50
      refute has_element?(view, "#calls-rows")
    end

    test "have the start and the end of a long name, as a client can call any" do
      record(name: "start#{String.duplicate("é", 5_000)}end")
      view = open()
      assert [name] = texts(view, "#calls-by-name tbody code")
      assert name =~ ~r/^starté+…é+end$/u
      assert byte_size(name) <= 203
      refute render(view) =~ String.duplicate("é", 101)
    end

    test "are apart when only their names' ends differ, past what's shown" do
      uri = "myapp://#{String.duplicate("x", 5_000)}/"
      record(method: "resources/read", name: uri <> "{id}")
      record(method: "resources/read", name: uri <> "{slug}", outcome: :tool_error)

      assert [failed, fine] = rows(open())
      assert failed =~ ~r"/{slug} resources/read 1 100%"
      assert fine =~ ~r"/{id} resources/read 1 0%"
    end
  end

  describe "the calls of one caller" do
    defp pick_caller(view, name) do
      [value] =
        for option <-
              view
              |> render()
              |> LazyHTML.from_fragment()
              |> LazyHTML.query("#calls-caller option"),
            LazyHTML.text(option) =~ name,
            value <- LazyHTML.attribute(option, "value"),
            do: value

      view |> element("#calls-caller") |> render_change(%{"caller" => value})
      render_async(view, @timeout)
      value
    end

    test "are the only ones counted once that caller is picked" do
      for _call <- 1..2, do: record(principal: "user:ada")
      record(principal: "user:ada", client_version: "2.4.0", outcome: :tool_error)
      record(principal: "user:grace", name: "greet", outcome: :tool_error)
      record(principal: nil, client_name: nil, name: "echo")

      view = open()
      assert length(rows(view)) == 3

      assert texts(view, "#calls-caller option") == [
               "All",
               "acme-support, user:ada (3)",
               "Gave no name (1)",
               "acme-support, user:grace (1)"
             ]

      pick_caller(view, "user:ada")
      assert ["refund_order tools/call 3 33.3% " <> _rest] = rows(view)
      assert [failure] = failures(view)
      assert failure =~ "refund_order"
      assert has_element?(view, "#calls header", "3 calls")

      pick_caller(view, "All")
      assert length(rows(view)) == 3
    end

    test "stay picked on Refresh, also once the history has dropped them" do
      record(principal: "user:ada")
      record(principal: "user:grace")
      view = open()
      pick_caller(view, "user:ada")

      History.trim(0)
      record(principal: "user:grace")
      click(view, "#calls header button", "Refresh")
      assert has_element?(view, "#calls", "No calls from this caller")
      pick_caller(view, "All")
      assert length(rows(view)) == 1
    end

    test "open in order in Session trace, without the principal in the address" do
      record(principal: "ada@example.com")
      record(principal: "user:grace")
      view = open()
      caller = pick_caller(view, "ada@example.com")
      refute caller =~ "ada"
      click(view, "#calls a", "Show these in order")
      assert_patch(view, "/runtime/session-trace?caller=#{caller}")
    end

    test "aren't a choice when there's one caller" do
      record([])
      refute has_element?(open(), "#calls-caller")
    end
  end

  describe "a call that asked the client a question" do
    setup do
      record(name: "ask", outcome: :ok)
      record(name: "ask", outcome: :input_required, trace_id: "asked")
      record(name: "ask", outcome: :tool_error)
      record(name: "greet")
    end

    test "is an outcome of its own, and not a failure" do
      view = open()

      # One of the two calls that were answered.
      assert ["ask tools/call Asked the client a question, 1 call 3 50% – 1 – " <> _, greet] =
               rows(view)

      refute greet =~ "Asked"

      assert texts(view, "#calls-failures-kind button") ==
               ["All 1", "Protocol 0", "Tool 1", "Exception 0"]

      assert ["2026-12-23 14:00:00 Tool ask " <> _] = failures(view)
    end

    test "has no error rate when no other was answered" do
      record(name: "only asks", outcome: :input_required)
      assert Enum.any?(rows(open()), &(&1 =~ "a question, 1 call 1 – – – –"))
    end

    test "links to the Tasks page when its elicitation was recorded" do
      open = fn session ->
        {:ok, view, _html} =
          live_isolated(build_conn(), PageLive,
            session: Map.merge(%{"page" => Calls, "tasks_path" => "/runtime/tasks"}, session)
          )

        render_async(view, @timeout)
        view
      end

      refute has_element?(open.(%{}), "a", "Asked the client a question")

      elicitation = %{
        id: "e1",
        requested_at: @at,
        expires_at: nil,
        name: "ask",
        trace_id: "asked"
      }

      :ok = History.record_elicitation(%{elicitation | trace_id: "another"})
      refute has_element?(open.(%{}), "a", "Asked the client a question")

      :ok = History.record_elicitation(elicitation)
      assert has_element?(open.(%{}), "a[href='/runtime/tasks']", "Asked the client a question")

      # Without a page to open.
      refute has_element?(open.(%{"tasks_path" => nil}), "a", "Asked the client a question")
    end
  end

  describe "recent failures" do
    test "are the latest first, with what happened" do
      record(outcome: :jsonrpc_error, error_code: -32002, name: "myapp://orders/{id}", at: @at)
      record(outcome: :tool_error, at: @at + 1_000_000)
      record(outcome: :tool_error, response_size: nil, at: @at + 2_000_000)
      record_exception(at: @at + 3_000_000)
      record(outcome: :ok, at: @at + 4_000_000)

      view = open()

      assert failures(view) == [
               "2026-12-23 14:00:03 Exception refund_order MyApp.Billing.GatewayError",
               "2026-12-23 14:00:02 Tool refund_order The tool answered with an error",
               "2026-12-23 14:00:01 Tool refund_order The tool answered with an error, 96 bytes",
               "2026-12-23 14:00:00 Protocol myapp://orders/{id} -32002 Resource not found"
             ]
    end

    test "can be one kind only" do
      record(outcome: :jsonrpc_error, error_code: -32602)
      record(outcome: :tool_error)

      view = open()
      assert has_element?(view, "#calls-failures-kind [aria-pressed=true]", "All 2")

      click(view, "#calls-failures-kind button", "Tool 1")
      assert has_element?(view, "#calls-failures-kind [aria-pressed=true]", "Tool 1")
      assert [failure] = failures(view)
      assert failure =~ "Tool"

      click(view, "#calls-failures-kind button", "Exception 0")
      assert has_element?(view, "#calls", "No failures of this kind.")
      assert length(rows(view)) == 1
    end

    test "of the kind picked before don't show while the page reads" do
      {os_pid, stuck} = Peer.start_stuck(:dashboard_calls_slow)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)
      record(outcome: :tool_error)
      view = open("/hurried/calls?node=all")

      for {pick, read} <- [{"Exception 0", "No failures of this kind."}, {"All 1", "96 bytes"}] do
        view |> element("#calls-failures-kind button", pick) |> render_click()
        assert has_element?(view, "#calls-failures-kind [aria-pressed=true]", pick)
        assert has_element?(view, "#calls [role=status]", "Loading…")
        refute has_element?(view, "#calls-failures")
        refute has_element?(view, "#calls", "No failures of this kind.")

        render_async(view, @timeout)
        refute has_element?(view, "#calls [role=status]")
        assert has_element?(view, "#calls", read)
      end
    end

    @tag :capture_log
    test "stay, with their own kind picked, when reading another fails" do
      record(outcome: :tool_error)
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => Calls})
      render_async(view, @timeout)

      send(view.pid, {:runtime_opts, timeout: :never})
      click(view, "#page-failures-kind button", "Exception 0")
      assert has_element?(view, "[role=alert]", "This is what was read before.")
      assert has_element?(view, "#page-failures-kind [aria-pressed=true]", "All 1")
      assert has_element?(view, "#page-failures", "96 bytes")

      send(view.pid, {:runtime_opts, []})
      click(view, "#page header button", "Refresh")
      refute has_element?(view, "[role=alert]")
      assert has_element?(view, "#page-failures-kind [aria-pressed=true]", "All 1")
      assert has_element?(view, "#page-failures", "96 bytes")
    end

    @tag :capture_log
    test "are as many as before when reading more fails, and then on Refresh" do
      for n <- 1..41, do: record(outcome: :tool_error, at: @at + n)
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => Calls})
      render_async(view, @timeout)

      send(view.pid, {:runtime_opts, timeout: :never})
      click(view, "#page button", "Show more")
      assert has_element?(view, "[role=alert]", "This is what was read before.")
      assert has_element?(view, "#page", "Showing 5 of 41.")

      send(view.pid, {:runtime_opts, []})
      click(view, "#page header button", "Refresh")
      assert has_element?(view, "#page", "Showing 5 of 41.")
      click(view, "#page button", "Show more")
      assert has_element?(view, "#page", "Showing 25 of 41.")
    end

    test "show 5, and more on request" do
      for n <- 1..41, do: record(outcome: :tool_error, at: @at + n)
      view = open()
      assert length(failures(view)) == 5
      assert has_element?(view, "#calls", "Showing 5 of 41.")

      click(view, "#calls button", "Show more")
      assert has_element?(view, "#calls", "Showing 25 of 41.")

      click(view, "#calls button", "Show more")
      assert length(failures(view)) == 41
      refute has_element?(view, "#calls button", "Show more")
    end

    test "say when nothing failed, in place of the list" do
      for _call <- 1..2, do: record([])
      view = open()
      assert has_element?(view, "#calls", "None of the 2 calls failed.")
      assert has_element?(view, "#calls-by-name")
      refute has_element?(view, "#calls-failures")
    end
  end

  describe "a failure" do
    defp open_failure(attrs) do
      record_exception(attrs)
      view = open()
      refute has_element?(view, "#calls-failures .more")
      click(view, "#calls-failures button", "14:00:00")
      view
    end

    test "opens to its request and stack trace, and closes" do
      view = open_failure(duration_us: 1_234_000)
      assert has_element?(view, "#calls-failures button[aria-expanded=true]")
      [facts] = texts(view, "#calls-failures .more dl")
      assert facts =~ "Took 1.2 s Client acme-support 2.3.0 Session …18ec759d Trace 0af76519"

      assert has_element?(view, ".more h3", "Request, 64 bytes")
      [request, exception] = texts(view, ".more pre")

      assert request ==
               ~s({ "name": "refund_order", "arguments": { "order_id": "ord_4192" } })

      assert exception ==
               "** (MyApp.Billing.GatewayError) " <>
                 "(phantom_mcp_dashboard) lib/calls.ex:88: Phantom.Dashboard.Calls.render/1 " <>
                 "MyApp.Gone.refund/2"

      assert has_element?(view, ".more", "An exception's text is never stored")

      click(view, "#calls-failures button", "14:00:00")
      refute has_element?(view, ".more")
    end

    test "stays open while the page reads again" do
      view = open_failure([])
      click(view, "#calls header button", "Refresh")
      assert has_element?(view, ".more")
    end

    test "has the text of its error, when that's recorded" do
      message = "A trace is already running.\nTry again when it ends."
      view = open_failure(outcome: :tool_error, stacktrace: nil, error_message: message)
      assert [row] = failures(view)
      assert row =~ "A trace is already running."
      refute row =~ "Try again"
      assert has_element?(view, ".more pre", "Try again when it ends.")
      refute has_element?(view, ".more", "error_messages: true")
    end

    test "says how to record the text of its error, when that's off" do
      view = open_failure(outcome: :tool_error, stacktrace: nil)
      assert has_element?(view, ".more", "error_messages: true")
    end

    test "that isn't an exception has no stack trace" do
      view = open_failure(outcome: :tool_error, stacktrace: nil)
      assert has_element?(view, ".more h3", "Request")
      refute has_element?(view, ".more h3", "Exception")
    end

    test "says where its trace ID is from" do
      for {origin, text} <- [
            client: "sent by the client",
            opentelemetry: "from OpenTelemetry",
            generated: "made by Phantom, so your tracing tool doesn't know it"
          ] do
        History.trim(0)
        view = open_failure(trace_origin: origin)
        assert has_element?(view, ".more dd", text)
        assert has_element?(view, ".more dd", "made by Phantom") == (origin == :generated)
      end
    end

    test "of a client without sessions says so, though each request has an ID" do
      view = open_failure(protocol_version: "2026-07-28")
      assert has_element?(view, ".more dd", "None: this client doesn't keep one")
      refute render(view) =~ "18ec759d"
    end

    test "of a client that sent an mcp-session-id all the same links to its end" do
      id = "019b4c1e-7a10-7000-8000-000018ec759d"

      view =
        open_failure(protocol_version: "2026-07-28", session_id: id, mcp_session_id: id)

      assert has_element?(
               view,
               ".more dd a[href='/runtime/session-trace?session=18ec759d']",
               "…18ec759d"
             )

      refute render(view) =~ id
    end

    test "leaves out what the history doesn't have" do
      :ok = History.record(%{at: @at, method: "tools/call", name: "x", outcome: :exception})
      view = open()
      click(view, "#calls-failures button", "14:00:00")
      assert texts(view, ".more dt") == []
      refute has_element?(view, ".more h3", "Request")
    end

    test "of a resource says that its request is the template" do
      uri = "myapp://orders/{id}"
      view = open_failure(method: "resources/read", name: uri, params: %{"uri" => uri})
      assert has_element?(view, ".more pre", uri)
      assert has_element?(view, ".more", "The values in its URI are never stored")
    end

    test "shows the start of a large request" do
      text = String.duplicate("é", 20_000)
      view = open_failure(params: %{"arguments" => %{"text" => text, "none" => nil}})
      [request, _exception] = texts(view, ".more pre")
      assert request =~ ~s("none": null)
      assert request =~ ~r/é…$/
      assert byte_size(request) < 11_000
    end
  end

  test "a deeply nested request is cut short while it's written, not after" do
    nested = Enum.reduce(1..20_000, "deepest", fn _level, value -> [value] end)
    record(outcome: :tool_error, params: %{"arguments" => nested})

    # Written whole it takes 400 MB, as each level is indented further.
    {pid, ref} =
      :erlang.spawn_opt(
        fn -> exit({:read, CallReader.on_node("all", 5, {"at", :desc}, nil)}) end,
        [:monitor, max_heap_size: %{size: 5_000_000, include_shared_binaries: true}]
      )

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, @timeout
    assert {:read, %{failures: [%{request: request}]}} = reason
    assert byte_size(request) <= 10_003
    assert String.ends_with?(request, "…")
  end

  # Phantom logs what handlers raise.
  @tag :capture_log
  test "a field marked redact: true never appears" do
    Phantom.Cache.register(MCPRouter)
    start_supervised!(Recorder)

    modern("1", "tools/call", tool("secret_boom", %{"token" => "s3cret", "region" => "eu"}))
    assert_receive {:conn, _conn}, @timeout
    :sys.get_state(Recorder)

    view = open()
    click(view, "#calls-failures button", ":")
    assert has_element?(view, ".more pre mark", "**redacted**")
    assert has_element?(view, ".more pre", ~s("region": "eu"))
    assert has_element?(view, ".more pre", ":erlang.binary_to_existing_atom")
    refute render(view) =~ "s3cret"
  end

  describe "without calls" do
    test "says that recording is off, and how to turn it on" do
      view = open()
      assert has_element?(view, "#calls", "Phantom isn't recording calls.")
      assert has_element?(view, "#calls details", "config :phantom_mcp_dashboard, :history")
      refute has_element?(view, "#calls table")
      refute has_element?(view, "#calls", "Recent failures")
    end

    test "says since when it's recording" do
      start_supervised!(Recorder)
      view = open()
      assert has_element?(view, "#calls", ~r/No calls yet\. Phantom has recorded since \d\d:\d\d/)
      assert has_element?(view, "#calls", "A call shows here after it finishes.")
    end

    test "doesn't say none were made when other entries took their place" do
      start_supervised!(Recorder)
      record([])
      for n <- 1..999, do: record(method: "a2a/push", name: "example.com", at: @at + n)
      assert ["refund_order " <> _] = rows(open())

      record(method: "a2a/push", name: "example.com", at: @at + 1_000_000)
      view = open()
      refute has_element?(view, "#calls", "No calls yet")
      assert has_element?(view, "#calls", "No calls in the history.")
      assert has_element?(view, "#calls", "It has only other entries, such as A2A requests.")

      assert texts(view, "#calls-history li") == [
               "History on #{node()} goes back to 2026-12-23 14:00:00. " <>
                 "It's full, so each new entry drops the oldest."
             ]
    end
  end

  describe "how far back the history goes" do
    test "is under the calls" do
      record([])
      record(method: "a2a/push", name: "example.com", at: @at - 60_000_000)
      assert [text] = texts(open(), "#calls-history li")

      assert text ==
               "History on #{node()} goes back to 2026-12-23 13:59:00, and isn't recorded now."

      start_supervised!(Recorder)

      assert texts(open(), "#calls-history li") == [
               "History on #{node()} goes back to 2026-12-23 13:59:00."
             ]
    end

    test "says when it's full" do
      start_supervised!(Recorder)
      for _call <- 1..1_000, do: record([])

      assert has_element?(
               open(),
               "#calls-history li",
               "It's full, so each new entry drops the oldest."
             )
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_calls)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    defp start_history(node) do
      {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      :ok
    end

    test "adds up each node's calls, and names the node of each failure", %{other: other} do
      start_history(other)
      for _call <- 1..10, do: record(duration_us: 1_000)
      record(outcome: :tool_error, duration_us: 1_000)

      for _call <- 1..9,
          do: :ok = :erpc.call(other, History, :record, [call(duration_us: 50_000)])

      failed = call(outcome: :jsonrpc_error, error_code: -32602, at: @at + 1, duration_us: 50_000)
      :ok = :erpc.call(other, History, :record, [failed])

      assert ["refund_order tools/call 11 9.1% – 1 – 1 ms " <> _] = rows(open())

      view = open("/runtime/calls?node=all")

      assert [
               "refund_order tools/call 21 9.5% 1 1 – 1 ms 50 ms – -32602 Invalid params 2026-12-23 14:00:00"
             ] = rows(view)

      assert [first, second] = failures(view)
      assert first =~ to_string(other)
      assert second =~ to_string(node())
      assert length(texts(view, "#calls-history li")) == 2
    end

    test "keeps long names apart, and adds up the same one", %{other: other} do
      start_history(other)
      long = String.duplicate("x", 5_000)
      middle = fn text -> long <> text <> long end
      record(name: middle.("one"))
      :ok = :erpc.call(other, History, :record, [call(name: middle.("one"))])

      :ok =
        :erpc.call(other, History, :record, [call(name: middle.("two"), outcome: :tool_error)])

      assert [two, one] = rows(open("/runtime/calls?node=all"))
      assert two =~ "tools/call 1 100%"
      assert one =~ "tools/call 2 0%"
    end

    test "starts at the first rows of another node", %{other: other} do
      start_history(other)
      for n <- 1..101, do: record(name: "tool #{n}")
      for n <- 1..101, do: :ok = :erpc.call(other, History, :record, [call(name: "tool #{n}")])

      view = open()
      click(view, "#calls-rows button", "Next")
      assert has_element?(view, "#calls-rows", "Showing 101–101 of 101")

      view |> element("#calls-nodes") |> render_change(%{"node" => to_string(other)})
      render_async(view, @timeout)
      assert has_element?(view, "#calls-rows", "Showing 1–100 of 101")
    end

    test "names one that keeps no history, beside what the others have", %{other: other} do
      record([])
      view = open("/runtime/calls?node=all")
      assert has_element?(view, "#calls [role=alert]", "Partial: #{other}: ")
      assert ["refund_order " <> _] = rows(view)
    end

    test "says that only the nodes that answered had no calls", %{other: other} do
      start_supervised!(Recorder)
      view = open("/runtime/calls?node=all")
      assert has_element?(view, "#calls [role=alert]", to_string(other))
      assert has_element?(view, "#calls", "No calls yet on the nodes that answered.")

      view = open("/runtime/calls?node=#{other}")
      assert has_element?(view, "#calls [role=alert]", to_string(other))
      refute has_element?(view, "#calls", "No calls yet")
      refute has_element?(view, "#calls", "isn't recording")
    end
  end

  test "names a node without phantom_mcp_dashboard, one that never answers and one that's gone" do
    {peer, bare} = Peer.start_bare(:dashboard_calls_bare)
    on_exit(fn -> Peer.stop(peer, bare) end)
    {os_pid, stuck} = Peer.start_stuck(:dashboard_calls_stuck)
    on_exit(fn -> Peer.kill(os_pid, stuck) end)
    record([])

    view = open("/hurried/calls?node=all")
    alert = "#calls [role=alert]"
    assert has_element?(view, alert, "#{bare}: doesn't run this version of phantom_mcp_dashboard")
    assert has_element?(view, alert, "Partial: #{stuck} timed out after 1 s")
    assert ["refund_order " <> _] = rows(view)

    assert has_element?(open("/runtime/calls?node=gone@host"), alert, "gone@host: not connected")
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#calls [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/calls") |> response(403)
  end
end
