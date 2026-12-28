defmodule Phantom.Dashboard.History.CaptureTest do
  # Telemetry handlers are global, and so is the history they record to.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phantom.DashboardTest.MCP

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.{Capture, Recorder}
  alias Phantom.DashboardTest.{BrokenStore, MCPRouter, WebhookClient}

  # Phantom logs what handlers raise, and Group that this node was renamed.
  @moduletag :capture_log

  @wait to_timeout(second: 5)
  @trace_id "0af7651916cd43dd8448eb211c80319c"
  @parent_id "b7ad6b7169203331"
  @traceparent "00-#{@trace_id}-#{@parent_id}-01"
  @client %{"name" => "Ada's client", "version" => "2.1"}
  @client_info "io.modelcontextprotocol/clientInfo"

  setup ctx do
    Phantom.Cache.register(MCPRouter)
    History.trim(0)
    start_supervised!(Recorder)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)

    %{id: "#{ctx.test}"}
  end

  # Waits for what the request's own process records.
  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + @wait) do
    cond do
      result = fun.() ->
        result

      System.monotonic_time(:millisecond) > deadline ->
        flunk("nothing was recorded in time")

      true ->
        receive do
        after
          5 -> eventually(fun, deadline)
        end
    end
  end

  defp entry(filters) do
    eventually(fn -> History.list(filters) != [] end)
    assert [entry] = History.list(filters)
    entry
  end

  defp elicitation(status) do
    eventually(fn -> History.elicitations(status: status) != [] end)
    assert [elicitation] = History.elicitations(status: status)
    elicitation
  end

  defp stored,
    do: inspect(:ets.tab2list(History), limit: :infinity, printable_limit: :infinity)

  # A session whose client can answer elicitations.
  defp initialize(id) do
    session_id = "session #{id}"

    params = %{
      "protocolVersion" => "2025-11-25",
      "capabilities" => %{"elicitation" => %{"url" => %{}}},
      "clientInfo" => @client
    }

    post("initialize", "initialize", params, session_id: session_id)
    assert_receive {:message, %{"id" => "initialize", "result" => _}}, @wait
    session_id
  end

  defp answer(session_id, elicitation_id, result) do
    send_message(%{"id" => elicitation_id, "result" => result}, session_id: session_id)
  end

  defp event(attrs \\ %{}) do
    Map.merge(
      %{
        method: "tools/call",
        name: "echo",
        params: tool("echo"),
        outcome: :ok,
        error_code: nil,
        request_id: 1,
        session_id: "s1",
        protocol_version: "2025-11-25",
        client_info: nil,
        response_size: 10,
        task: nil,
        trace_id: @trace_id,
        span_id: @parent_id,
        parent_span_id: nil,
        trace_origin: :generated
      },
      attrs
    )
  end

  defp stop(meta), do: execute([:phantom, :dispatch, :stop], %{duration: 1}, meta)

  # Returns once it's recorded, as `sync/0` does for what this process did before.
  defp execute(event, measurements, meta) do
    :telemetry.execute(event, measurements, meta)
    sync()
  end

  defp sync do
    :sys.get_state(Recorder)
    :ok
  end

  describe "the capture option" do
    defp restart(config) do
      capture_log(fn -> Application.stop(:phantom_mcp_dashboard) end)
      Application.put_env(:phantom_mcp_dashboard, :history, config)
      :ok = Application.start(:phantom_mcp_dashboard)
    end

    defp attached do
      for %{id: Capture, event_name: event} <- :telemetry.list_handlers([:phantom]), do: event
    end

    setup do
      stop_supervised!(Recorder)
      on_exit(fn -> restart([]) end)
    end

    test "is off by default", %{id: id} do
      for config <- [[], [capture: false], [max_entries: 5]] do
        restart(config)
        assert attached() == []
      end

      post(id, "tools/call", tool("echo"))
      assert_receive {:conn, _}, @wait
      assert History.list() == []
    end

    test "attaches when the application starts, and detaches when it stops", %{id: id} do
      restart(capture: true, max_entries: 5)

      assert Enum.sort(attached()) == [
               [:phantom, :a2a, :dispatch, :exception],
               [:phantom, :a2a, :dispatch, :stop],
               [:phantom, :a2a, :push, :dropped],
               [:phantom, :a2a, :push, :exception],
               [:phantom, :a2a, :push, :stop],
               [:phantom, :dispatch, :exception],
               [:phantom, :dispatch, :stop],
               [:phantom, :elicitation, :requested],
               [:phantom, :elicitation, :resolved],
               [:phantom, :task, :sent]
             ]

      post(id, "tools/call", tool("echo"))
      assert %{outcome: :ok} = entry(name: "echo")

      capture_log(fn -> Application.stop(:phantom_mcp_dashboard) end)
      assert attached() == []
    end

    test "leaves out the requests turned away until that's turned on too", %{id: id} do
      rejected = [:phantom, :plug, :request, :rejected]

      for config <- [
            [capture: true],
            [capture: true, auth_failures: false],
            [auth_failures: true]
          ] do
        restart(config)
        refute rejected in attached()
        refute Capture.recording_since(rejected)
      end

      restart(capture: true, auth_failures: true)
      assert rejected in attached()
      assert Capture.recording_since(rejected) == Capture.recording_since()

      post(id, "tools/call", tool("echo"))
      assert %{outcome: :ok} = entry(name: "echo")
    end

    test "detaches when the application stops while its store hangs" do
      restart(capture: true)
      break_store({:wait, self()})
      :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event())
      assert_receive {:store_waits, recorder}, @wait

      Phantom.Dashboard.Supervisor |> Process.whereis() |> Process.exit(:kill)
      eventually(fn -> attached() == [] end)

      ref = Process.monitor(recorder)
      send(recorder, :go)
      assert_receive {:DOWN, ^ref, _, _, _}, @wait
    end
  end

  describe "a call" do
    test "of a tool, a prompt or a resource is one entry", %{id: id} do
      before = System.system_time(:microsecond)

      for {method, params, name} <- [
            {"tools/call", tool("echo", %{"text" => "hi"}), "echo"},
            {"prompts/get", tool("greet"), "greet"},
            {"resources/read", %{"uri" => "myapp://orders/42"}, "myapp://orders/{id}"}
          ] do
        session_id = "#{method} #{id}"
        post(id, method, params, session_id: session_id)

        assert %{outcome: :ok, name: ^name, session_id: ^session_id, error_code: nil} =
                 entry = entry(method: method)

        assert entry.at >= before
        assert entry.duration_us > 0
        assert entry.response_size > 0
        assert entry.request_size == byte_size(JSON.encode!(entry.params))
        assert entry.trace_id =~ ~r/^[0-9a-f]{32}$/
        assert entry.span_id =~ ~r/^[0-9a-f]{16}$/
        assert entry.parent_span_id == nil
        assert entry.trace_origin == :generated
        refute Map.has_key?(entry, :stacktrace)
      end

      assert [%{params: %{"arguments" => %{"text" => "hi"}}}] = History.list(name: "echo")
    end

    test "that fails says which of the three ways, and how long it took", %{id: id} do
      post("1 #{id}", "tools/call", tool("slow_error"))
      assert %{outcome: :tool_error, error_code: nil} = entry = entry(name: "slow_error")
      assert entry.duration_us >= 200_000

      post("2 #{id}", "tools/call", tool("unknown"))
      assert %{outcome: :jsonrpc_error, error_code: -32602} = entry(name: "unknown")

      post("3 #{id}", "tools/call", tool("boom", %{"text" => "this"}))

      assert %{outcome: :exception, error_code: -32603, error_class: "RuntimeError"} =
               entry = entry(name: "boom")

      refute inspect(Map.delete(entry, :params)) =~ "can't use this"
      assert entry.params == tool("boom", %{"text" => "this"})
      assert entry.response_size == nil

      assert [%{module: MCPRouter, function: :boom, arity: 2, file: file, line: line} | _] =
               entry.stacktrace

      assert file =~ ~r/mcp_router.ex$/
      assert is_integer(line)
    end

    test "that asked the client a question isn't a failure", %{id: id} do
      modern(id, "tools/call", tool("ask"))
      assert %{outcome: :input_required} = entry(name: "ask")
    end

    test "that's cancelled is recorded as cancelled", %{id: id} do
      stream = post(id, "tools/call", tool("hang"))
      assert_receive {:plug_conn, :sent}, @wait
      Phantom.Session.finish(stream)
      assert %{outcome: :cancelled, response_size: nil} = entry(name: "hang")
    end

    test "that throws is recorded without what was thrown", %{id: id} do
      capture_log(fn ->
        stream = post(id, "tools/call", tool("throws"))

        assert %{outcome: :exception, error_class: "throw"} = entry(name: "throws")

        Phantom.Session.finish(stream)
      end)

      refute stored() =~ "s3cret"
    end

    test "is all that's listed without a kind, and a notification isn't recorded" do
      send_message(%{"method" => "notifications/x", "params" => %{}})
      assert_receive {:conn, _}, @wait

      send_message(%{"method" => "tools/call", "params" => tool("echo")})
      assert_receive {:conn, _}, @wait

      stop(event(%{request_id: nil}))
      stop(event(%{request_id: nil, method: "notifications/x"}))
      stop(event(%{method: "tools/list"}))
      assert History.list() == []
      assert [%{method: "tools/list"}] = History.list(kind: :request)
    end

    test "answered with a task has the task's ID and status", %{id: id} do
      modern(id, "tools/call", tool("start_task"))
      assert %{task_id: "task-1", task_status: :working} = entry(name: "start_task")

      post(id, "tools/call", tool("echo"))
      assert %{task_id: nil, task_status: nil} = entry(name: "echo")
    end
  end

  describe "another request" do
    test "is an entry of its own kind, in its client's session", %{id: id} do
      session_id = initialize(id)
      params = %{"filter" => "s3cret"}
      post("list", "tools/list", params, session_id: session_id)
      assert_receive {:message, %{"id" => "list"}}, @wait
      eventually(fn -> length(History.list(kind: :request)) == 2 end)

      assert [list, initialize] = History.list(kind: :request, session_id: session_id)
      assert %{method: "initialize", client_name: "Ada's client", outcome: :ok} = initialize

      assert %{method: "tools/list", name: nil, outcome: :ok, trace_origin: :generated} = list
      assert is_integer(list.duration_us) and is_integer(list.response_size)
      assert is_binary(list.span_id)
      refute is_map_key(list, :params) or is_map_key(list, :request_size)
      refute stored() =~ "s3cret"
    end

    test "that polls a task has its status, and that raises its exception", %{id: id} do
      modern(id, "tasks/get", %{"taskId" => "task-1", "name" => "task-1"})
      assert_receive {:conn, _conn}, @wait
      eventually(fn -> History.list(kind: :request) != [] end)

      assert [%{method: "tasks/get", task_id: "task-1", task_status: :working}] =
               History.list(kind: :request)

      execute(
        [:phantom, :dispatch, :exception],
        %{duration: 1},
        event(%{method: "tools/list", outcome: :exception})
        |> Map.merge(%{kind: :error, reason: :badarg, stacktrace: []})
      )

      assert [%{outcome: :exception, error_class: "ArgumentError"} | _] =
               History.list(kind: :request)
    end

    test "has only the start of a long method, which a client can make up" do
      stop(event(%{method: String.duplicate("x", 1_000_000)}))
      assert [%{method: method}] = History.list(kind: :request)
      assert method == String.duplicate("x", 100)
    end
  end

  describe "a call's trace" do
    test "groups the calls of a client that has no session", %{id: id} do
      for n <- 1..2 do
        modern("#{n} #{id}", "tools/call", tool("echo"), meta: %{"traceparent" => @traceparent})
      end

      modern("other #{id}", "tools/call", tool("echo"))
      eventually(fn -> length(History.list()) == 3 end)

      assert [one, two] = History.list(trace_id: @trace_id)
      assert one.session_id != two.session_id
      assert one.span_id != two.span_id
      assert %{parent_span_id: @parent_id, trace_origin: :client} = one
    end

    test "says where it came from, and lists by it" do
      for origin <- [:client, :opentelemetry, :generated] do
        stop(event(%{trace_origin: origin, name: "#{origin}"}))
      end

      for origin <- [:client, :opentelemetry, :generated] do
        name = "#{origin}"
        assert [%{name: ^name, trace_origin: ^origin}] = History.list(trace_origin: origin)
      end
    end
  end

  describe "a call's session" do
    test "is the mcp-session-id that a 2026-07-28 client sent", %{id: id} do
      header = "header #{id}"

      for n <- 1..2,
          do: modern("#{n} #{id}", "tools/call", tool("echo"), mcp_session_id: header)

      modern("list #{id}", "tools/list", %{}, mcp_session_id: header)
      eventually(fn -> length(History.list(session_id: header)) == 2 end)
      eventually(fn -> length(History.list(session_id: header, kind: :request)) == 1 end)
      assert Enum.all?(History.list(), &(&1.mcp_session_id == header))
    end

    test "is one of its own when that client sent none", %{id: id} do
      for n <- 1..2, do: modern("#{n} #{id}", "tools/call", tool("echo"))
      eventually(fn -> length(History.list()) == 2 end)
      assert [%{mcp_session_id: nil} = one, %{mcp_session_id: nil} = two] = History.list()
      assert is_binary(one.session_id) and one.session_id != two.session_id
    end

    test "is the header's for a question too", %{id: id} do
      modern(id, "tools/call", tool("ask_briefly"), mcp_session_id: "header")

      assert %{session_id: "header", mcp_session_id: "header"} = elicitation(:resolved)
    end
  end

  describe "a call's principal" do
    test "is kept for calls and other requests, and lists by it", %{id: id} do
      modern("ada #{id}", "tools/call", tool("echo"), principal: "user:ada")
      modern("list #{id}", "tools/list", %{}, principal: "user:ada")
      modern("none #{id}", "tools/call", tool("echo"))

      assert %{principal: "user:ada", name: "echo"} = entry(principal: "user:ada")
      assert %{method: "tools/list"} = entry(principal: "user:ada", kind: :request)
      assert %{principal: nil} = entry(principal: nil)
    end
  end

  describe "the text of an error" do
    test "isn't kept until that's turned on", %{id: id} do
      modern(id, "tools/call", tool("slow_error"))
      assert %{outcome: :tool_error} = entry = entry(name: "slow_error")
      refute Map.has_key?(entry, :error_message)
    end

    test "is kept once it's on, but an exception's never is", %{id: id} do
      Application.put_env(:phantom_mcp_dashboard, :history, error_messages: true)
      modern("tool #{id}", "tools/call", tool("slow_error"))
      assert %{error_message: "failed"} = entry(name: "slow_error")

      modern("boom #{id}", "tools/call", tool("boom", %{"text" => "s3cret"}))
      refute inspect(entry(name: "boom").error_class) =~ "s3cret"
      refute Map.get(entry(name: "boom"), :error_message)
    end

    test "is cut when it's long" do
      Application.put_env(:phantom_mcp_dashboard, :history, error_messages: true)
      long = String.duplicate("é", 20_000)
      stop(event(%{name: "long", outcome: :tool_error, error_message: long}))
      assert byte_size(entry(name: "long").error_message) < 10_010
    end
  end

  describe "a call's client" do
    test "is kept for both protocols, and lists by name and version", %{id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("echo"), session_id: session_id)

      assert %{client_name: "Ada's client", protocol_version: "2025-11-25"} =
               entry(client_name: "Ada's client", client_version: "2.1")

      info = %{"name" => "Grace's client", "version" => "3"}
      modern(id, "tools/call", tool("echo"), meta: %{@client_info => info})

      assert %{client_version: "3", protocol_version: "2026-07-28"} =
               entry(client_name: "Grace's client")

      modern(id, "prompts/get", tool("greet"))
      assert %{client_version: nil} = entry(client_name: nil)
      assert History.list(client_name: "Ada's client", client_version: "3") == []
    end
  end

  describe "what's never stored" do
    test "a redacted value", %{id: id} do
      args = %{"token" => "tok_s3cret", "region" => "eu"}
      masked = %{"token" => "**redacted**", "region" => "eu"}

      post("1 #{id}", "tools/call", tool("secret", args))
      assert entry(name: "secret").params["arguments"] == masked

      post("2 #{id}", "tools/call", tool("secret_boom", args))

      assert %{error_class: "ArgumentError"} = entry = entry(name: "secret_boom")
      assert entry.params["arguments"] == masked
      assert [_ | _] = entry.stacktrace

      refute stored() =~ "s3cret"
    end

    test "what's in _meta, which the request's size leaves out", %{id: id} do
      meta = %{
        "traceparent" => @traceparent,
        "baggage" => "user=bag_s3cret",
        @client_info => @client
      }

      params = tool("echo", %{"text" => "hi"})
      modern("1 #{id}", "tools/call", params, meta: meta)

      assert %{client_name: "Ada's client", client_version: "2.1", trace_id: @trace_id} =
               entry = entry(name: "echo")

      assert entry.params == params
      assert entry.request_size == byte_size(JSON.encode!(params))

      params = tool("boom", %{"text" => "hi"})
      modern("2 #{id}", "tools/call", params, meta: meta)
      assert %{params: ^params, outcome: :exception} = entry = entry(name: "boom")
      assert entry.request_size == byte_size(JSON.encode!(params))

      refute stored() =~ "s3cret"
      refute stored() =~ "baggage"
    end

    test "a resource's URI, also when reading it raises", %{id: id} do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        for kind <- ["orders", "broken"] do
          name = "myapp://#{kind}/{id}"
          post("#{kind} #{id}", "resources/read", %{"uri" => "myapp://#{kind}/order-xyz"})
          entry = entry(name: name)
          assert entry.params == %{"uri" => name}
          assert entry.request_size == byte_size(JSON.encode!(%{"uri" => name}))
        end
      end)

      assert %{outcome: :exception, error_class: "RuntimeError"} =
               entry = entry(name: "myapp://broken/{id}")

      assert Enum.any?(entry.stacktrace, &match?(%{module: MCPRouter, function: :broken}, &1))
      refute stored() =~ "order-xyz"
    end

    test "a resource's URI that an event holds, whatever its method" do
      uri = "myapp://orders/uri_s3cret?token=query_s3cret"
      read = %{method: "resources/read", name: "myapp://orders/{id}"}
      params = %{"uri" => uri, "later" => uri}

      stop(event(Map.merge(read, %{params: params})))
      stop(event(%{read | name: "myapp://"} |> Map.put(:params, params)))
      stop(event(%{params: Map.merge(tool("echo"), params)}))
      stop(event(%{method: "prompts/get", params: Map.merge(tool("greet"), params)}))

      for method <- ["resources/subscribe", "resources/unsubscribe", "resources/directory/read"],
          do: stop(event(%{read | method: method} |> Map.put(:params, params)))

      listen = %{"notifications" => %{"resourceSubscriptions" => [uri]}}
      stop(event(%{method: "subscriptions/listen", name: nil, params: listen}))

      exception = %{
        outcome: :exception,
        kind: :error,
        reason: %RuntimeError{message: uri},
        stacktrace: [],
        session: %{id: "s1"},
        params: params,
        request: %Phantom.Request{
          id: 1,
          method: "resources/read",
          params: params,
          router: MCPRouter
        }
      }

      execute(
        [:phantom, :dispatch, :exception],
        %{duration: 1},
        event() |> Map.merge(read) |> Map.merge(exception)
      )

      assert [
               %{outcome: :exception, params: %{"uri" => "myapp://orders/{id}"}},
               %{method: "prompts/get"},
               %{method: "tools/call", params: tool_params},
               %{name: "myapp://", params: %{"uri" => "myapp://"}},
               %{params: %{"uri" => "myapp://orders/{id}"} = read_params, request_size: size}
             ] = History.list()

      assert tool_params == tool("echo")
      assert size == byte_size(JSON.encode!(read_params))
      refute stored() =~ "s3cret"
    end

    test "the text of an exception, which can hold the session or _meta", %{id: id} do
      modern(id, "tools/call", tool("tell_all"), meta: %{"baggage" => "bag_s3cret"})

      assert %{error_class: "RuntimeError", stacktrace: [_ | _]} = entry(name: "tell_all")
      refute stored() =~ "s3cret"
      refute stored() =~ "baggage"
    end

    test "anything else an event holds" do
      extra = %{
        later: "extra_s3cret",
        request: %{params: %{}, method: "tools/call", router: MCPRouter, spec: nil, id: 1},
        session: %{id: "s1", assigns: %{token: "session_s3cret"}}
      }

      stop(Map.merge(event(), extra))

      exception = %{
        outcome: :exception,
        kind: :error,
        reason: %RuntimeError{message: "reason_s3cret"},
        stacktrace: [
          {MCPRouter, :echo, ["args_s3cret", 2], [file: ~c"a.ex", line: 3, error_info: "s3cret"]},
          {fn _ -> "s3cret" end, ["s3cret"], []}
        ]
      }

      execute(
        [:phantom, :dispatch, :exception],
        %{duration: 1},
        event() |> Map.merge(extra) |> Map.merge(exception)
      )

      execute([:phantom, :task, :sent], %{system_time: 1}, %{
        task_id: "t1",
        status: :working,
        session_id: "s1",
        trace_id: @trace_id,
        trace_origin: :client,
        later: "s3cret"
      })

      execute([:phantom, :elicitation, :requested], %{system_time: 1}, %{
        elicitation_id: "e1",
        mode: :form,
        message: "Which color?",
        fields: [%{name: "color", type: :string, default: "s3cret"}],
        url_host: nil,
        timeout_ms: 1,
        expires_at: DateTime.utc_now(),
        call: %{request_id: 1, name: "ask", later: "s3cret"},
        session_id: "s1",
        client_info: nil,
        protocol_version: "2025-11-25",
        trace_id: @trace_id,
        trace_origin: :client,
        later: "s3cret"
      })

      execute([:phantom, :elicitation, :resolved], %{duration: 1}, %{
        elicitation_id: "e1",
        outcome: :accepted,
        later: "s3cret"
      })

      assert [_task, %{stacktrace: stacktrace}, _stop] = History.list()

      assert [
               %{module: MCPRouter, function: :echo, arity: 2, line: 3},
               %{module: __MODULE__, arity: 1, line: nil}
             ] = stacktrace

      assert [%{outcome: :accepted}] = History.elicitations()
      refute stored() =~ "s3cret"
    end
  end

  test "an entry doesn't hold on to the body of its request" do
    padding = String.duplicate("x", 1_000_000)
    text = String.duplicate("t", 200)
    :erlang.garbage_collect()
    before = :erlang.memory(:binary)

    for n <- 1..100 do
      body =
        JSON.encode!(%{
          "id" => "a request's ID, of more than 64 bytes, so that it refers to the body #{n}",
          "method" => "tools/call",
          "params" =>
            Map.put(tool("boom", %{"text" => text, text => text}), "_meta", %{"p" => padding})
        })

      %{"params" => params, "id" => id} = JSON.decode!(body)
      %{"arguments" => %{"text" => decoded}} = params
      # Otherwise this test doesn't show anything.
      assert :binary.referenced_byte_size(decoded) > 1_000_000

      request = %Phantom.Request{
        id: id,
        method: "tools/call",
        params: params,
        router: MCPRouter
      }

      meta = %{
        name: decoded,
        params: Map.delete(params, "_meta"),
        session_id: decoded,
        mcp_session_id: decoded,
        request_id: id,
        client_info: %{name: decoded, version: decoded},
        task: %{id: decoded, status: :working}
      }

      stop(event(meta))

      execute(
        [:phantom, :dispatch, :exception],
        %{duration: 1},
        event(meta)
        |> Map.merge(%{outcome: :exception, request: request, session: %{id: "s1"}})
        |> Map.merge(%{kind: :error, reason: :badarg, stacktrace: []})
      )
    end

    entries = History.list()
    assert length(entries) == 200

    # Not the string's own size, which OTP 27 gives in bits for a small one.
    for binary <- binaries(entries), do: assert(:binary.referenced_byte_size(binary) < 1_000)

    :erlang.garbage_collect()
    assert :erlang.memory(:binary) - before < 10_000_000
  end

  defp binaries(binary) when is_binary(binary), do: [binary]
  defp binaries(list) when is_list(list), do: Enum.flat_map(list, &binaries/1)
  defp binaries(%{} = map), do: map |> Map.to_list() |> binaries()
  defp binaries({key, value}), do: binaries(key) ++ binaries(value)
  defp binaries(_other), do: []

  test "a task's pushed states are recorded, so its last one can be read back", %{id: id} do
    task_id = "pushed #{id}"

    stream =
      modern(id, "subscriptions/listen", %{"notifications" => %{"taskIds" => [task_id]}},
        meta: %{"traceparent" => @traceparent}
      )

    assert_receive {:message, %{"method" => "notifications/subscriptions" <> _}}, @wait

    Phantom.Tracker.notify_task_updated(task_id)

    assert %{task_id: ^task_id, task_status: :working, trace_id: @trace_id, at: at} =
             entry(method: "notifications/tasks")

    assert_in_delta at, System.system_time(:microsecond), 5_000_000
    Phantom.Session.finish(stream)

    execute([:phantom, :task, :sent], %{system_time: 1}, %{
      task_id: task_id,
      status: :completed,
      session_id: "s1",
      trace_id: nil,
      trace_origin: nil
    })

    assert [%{task_status: :completed}, %{task_status: :working}] =
             History.list(task_id: task_id)
  end

  describe "a task" do
    defp task(id) do
      eventually(fn -> Enum.find(History.tasks(), &(&1.id == id)) end)
    end

    defp poll(id, task_id) do
      modern(id, "tasks/get", %{"taskId" => task_id, "name" => task_id})
      assert_receive {:conn, _conn}, @wait
      :sys.get_state(Recorder)
    end

    test "has the tool that started it, and when", %{id: id} do
      modern(id, "tools/call", tool("start_task"))
      %{sent_at: at} = task = task("task-1")

      assert task == %{
               id: "task-1",
               status: :working,
               name: "start_task",
               started_at: at,
               sent_at: at,
               states: [{at, :working}]
             }

      assert_in_delta at, System.system_time(:microsecond), 5_000_000
    end

    test "has what a client that polls it was last told, and no poll is among the calls",
         %{id: id} do
      modern("start #{id}", "tools/call", tool("start_task"))
      assert_receive {:conn, _conn}, @wait
      %{started_at: started_at} = task("task-1")
      for n <- 1..3, do: poll("#{n} #{id}", "task-1")

      assert [%{status: :working, name: "start_task"} = task] = History.tasks()
      assert length(task.states) == 4
      assert List.last(task.states) == {started_at, :working}
      assert task.asked_at == task.sent_at
      assert task.asked_at > started_at
      assert [%{method: "tools/call"}] = History.list()
    end

    test "has when each state was sent", %{id: id} do
      :ok = History.record_task(%{id: "completed-1", status: :working, sent_at: 1})
      :ok = History.record_task(%{id: "completed-1", status: :working, sent_at: 2})
      poll(id, "completed-1")

      assert [%{status: :completed, sent_at: at, asked_at: at} = task] = History.tasks()
      assert task.states == [{at, :completed}, {2, :working}, {1, :working}]
      refute stored() =~ "task_s3cret"
    end

    # Each is recorded from the process that sent it, so a quick poll can come first.
    test "keeps its newest state when what was sent before that is recorded late" do
      poll = %{id: "t1", status: :completed, sent_at: 20, asked_at: 20}
      start = %{id: "t1", status: :working, sent_at: 10, name: "start_task", started_at: 10}
      for sent <- [poll, start], do: :ok = History.record_task(sent)

      task = Map.merge(start, poll)
      assert History.tasks() == [Map.put(task, :states, [{20, :completed}, {10, :working}])]

      :ok = History.record_task(%{id: "t1", status: :input_required, sent_at: 15, asked_at: 15})
      states = [{20, :completed}, {15, :input_required}, {10, :working}]
      assert History.tasks() == [Map.put(task, :states, states)]
    end

    test "has when a client last asked, when that's recorded after a state that was pushed" do
      :ok = History.record_task(%{id: "t1", status: :completed, sent_at: 20})
      :ok = History.record_task(%{id: "t1", status: :working, sent_at: 10, asked_at: 10})
      :ok = History.record_task(%{id: "t1", status: :working, sent_at: 5, asked_at: 5})
      assert [%{status: :completed, sent_at: 20, asked_at: 10}] = History.tasks()
    end

    test "has a state that was pushed, which no client asked for" do
      execute([:phantom, :task, :sent], %{system_time: 1}, %{
        task_id: "t1",
        status: :failed,
        session_id: "s1",
        trace_id: nil,
        trace_origin: nil
      })

      assert %{status: :failed} = task = task("t1")
      refute is_map_key(task, :asked_at)
      refute is_map_key(task, :name)
    end

    test "isn't there when Phantom has none, or sent no state of it", %{id: id} do
      poll("1 #{id}", "missing-1")
      modern("2 #{id}", "tasks/cancel", %{"taskId" => "task-1", "name" => "task-1"})
      assert_receive {:conn, _conn}, @wait
      modern("3 #{id}", "tools/call", tool("echo"))
      assert_receive {:conn, _conn}, @wait
      :sys.get_state(Recorder)

      assert [%{name: "echo"}] = History.list()
      assert History.tasks() == []
    end
  end

  describe "an elicitation" do
    test "of the older protocol waits, and then has its outcome", %{id: id} do
      session_id = initialize(id)

      for {result, outcome} <- [
            {%{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}, :accepted},
            {%{"action" => "decline"}, :declined}
          ] do
        post("#{outcome} #{id}", "tools/call", tool("ask"), session_id: session_id)
        waiting = elicitation(:waiting)

        assert %{
                 mode: :form,
                 message: "Which color?",
                 fields: ["color", "count"],
                 url_host: nil,
                 name: "ask",
                 session_id: ^session_id,
                 client_name: "Ada's client",
                 client_version: "2.1",
                 protocol_version: "2025-11-25",
                 outcome: nil,
                 resolved_at: nil
               } = waiting

        assert waiting.expires_at - waiting.requested_at > 290_000_000

        answer(session_id, waiting.id, result)
        eventually(fn -> History.elicitations(status: :waiting) == [] end)

        assert [%{outcome: ^outcome} = resolved | _] = History.elicitations(status: :resolved)
        assert resolved.resolved_at >= waiting.requested_at

        assert Map.drop(resolved, [:status, :outcome, :resolved_at]) ==
                 Map.drop(waiting, [:status, :outcome, :resolved_at])
      end

      eventually(fn -> length(History.list(name: "ask")) == 2 end)
      refute stored() =~ "s3cret"
    end

    test "of 2026-07-28 waits, and then has its outcome", %{id: id} do
      for {response, outcome} <- [
            {%{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}, :accepted},
            {%{"action" => "decline"}, :declined}
          ] do
        id = "#{outcome} #{id}"

        modern(id, "tools/call", tool("ask"),
          meta: %{"traceparent" => @traceparent, @client_info => @client}
        )

        assert %{
                 message: "Which color?",
                 trace_id: @trace_id,
                 client_name: "Ada's client",
                 protocol_version: "2026-07-28"
               } = elicitation(:waiting)

        follow_up(id, "ask", response)
        eventually(fn -> History.elicitations(status: :waiting) == [] end)
        assert [%{outcome: ^outcome} | _] = History.elicitations(status: :resolved)
      end

      eventually(fn -> length(History.list(name: "ask")) == 4 end)
      refute stored() =~ "s3cret"
    end

    test "that times out has that outcome, on both protocols", %{id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("ask_briefly"), session_id: session_id)
      assert %{outcome: :timeout, session_id: ^session_id} = elicitation(:resolved)

      History.trim(0)
      modern(id, "tools/call", tool("ask_briefly"))
      assert %{outcome: :timeout, protocol_version: "2026-07-28"} = elicitation(:resolved)
    end

    test "for a URL has only its host", %{id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("ask_url"), session_id: session_id)

      assert %{mode: :url, url_host: "login.example.com", fields: [], message: "Sign in"} =
               waiting = elicitation(:waiting)

      refute stored() =~ "s3cret"
      answer(session_id, waiting.id, %{"action" => "accept"})
      assert %{outcome: :accepted} = elicitation(:resolved)
    end

    test "past its time without an outcome has lapsed" do
      for {id, version, seconds} <- [
            {"past", "2025-11-25", -1},
            {"past too", "2026-07-28", -1},
            {"future", "2026-07-28", 60}
          ] do
        execute([:phantom, :elicitation, :requested], %{system_time: 1}, %{
          elicitation_id: id,
          mode: :form,
          message: "Which color?",
          fields: [],
          url_host: nil,
          timeout_ms: 1,
          expires_at: DateTime.add(DateTime.utc_now(), seconds),
          call: nil,
          session_id: "s1",
          client_info: nil,
          protocol_version: version,
          trace_id: nil,
          trace_origin: nil
        })
      end

      assert [%{id: "future"}] = History.elicitations(status: :waiting)

      assert Enum.sort(for e <- History.elicitations(status: :lapsed), do: e.id) ==
               ["past", "past too"]
    end

    test "is never in what a call that raises with the answer records", %{id: id} do
      session_id = initialize(id)
      content = %{"color" => "answer_s3cret", "later" => "later_s3cret"}
      accept = %{"action" => "accept", "content" => content}

      post("1 #{id}", "tools/call", tool("ask_badly"), session_id: session_id)
      answer(session_id, elicitation(:waiting).id, accept)

      assert %{error_class: "RuntimeError"} = entry(name: "ask_badly", session_id: session_id)

      modern("2 #{id}", "tools/call", tool("ask_badly"))
      follow_up("2 #{id}", "ask_badly", accept)

      eventually(fn ->
        Enum.count(History.list(name: "ask_badly"), &(&1.outcome == :exception)) == 2
      end)

      modern("3 #{id}", "tools/call", tool("reenter_badly"))
      # A call is recorded after its answer is sent, so the follow-up could be first.
      entry(name: "reenter_badly")
      follow_up("3 #{id}", "reenter_badly", accept)
      eventually(fn -> length(History.list(name: "reenter_badly")) == 2 end)

      assert [%{outcome: :exception}, %{outcome: :input_required}] =
               History.list(name: "reenter_badly")

      refute stored() =~ "s3cret"
    end

    test "asked before capture was turned on isn't stored when its call raises", %{id: id} do
      stop_supervised!(Recorder)
      session_id = initialize(id)
      post(id, "tools/call", tool("ask_badly"), session_id: session_id)

      assert_receive {:message, %{"method" => "elicitation/create", "id" => elicitation_id}},
                     @wait

      start_supervised!(Recorder)
      accept = %{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}
      answer(session_id, elicitation_id, accept)

      assert %{error_class: "RuntimeError"} = entry(name: "ask_badly")
      assert History.elicitations() == []
      refute stored() =~ "s3cret"
    end
  end

  # Under 2026-07-28, the client answers by calling the tool again.
  defp follow_up(id, name, response) do
    assert_receive {:message, %{"id" => ^id, "result" => %{"requestState" => token}}}, @wait

    modern(
      "follow-up #{id}",
      "tools/call",
      Map.merge(tool(name), %{
        "requestState" => token,
        "inputResponses" => %{"elicitation" => response}
      })
    )
  end

  describe "a request turned away" do
    @rejected [:phantom, :plug, :request, :rejected]

    setup do
      stop_supervised!(Recorder)
      Application.put_env(:phantom_mcp_dashboard, :history, auth_failures: true)
      start_supervised!(Recorder)
      :ok
    end

    defp turn_away(headers) do
      conn = Plug.Test.conn(:post, "/mcp", %{"id" => 1, "method" => "ping"})

      conn =
        Enum.reduce(headers, conn, fn {name, value}, conn ->
          Plug.Conn.put_req_header(conn, name, value)
        end)

      assert %{status: 403} = Phantom.Plug.call(conn, Phantom.Plug.init(router: MCPRouter))
      sync()
    end

    test "is kept with its reason and the origin that was refused, apart from the calls" do
      before = System.system_time(:microsecond)
      turn_away([{"origin", "https://evil.example"}])

      assert [%{at: at} = rejection] = History.list(kind: :auth_failure)
      assert at >= before

      assert Map.drop(rejection, [:at, :seq]) == %{
               kind: :auth_failure,
               reason: :origin_not_allowed,
               status: 403,
               path: nil,
               origin: "https://evil.example"
             }

      assert History.list() == []
    end

    test "has no token and no other header" do
      turn_away([
        {"origin", "https://evil.example"},
        {"authorization", "Bearer token_s3cret"},
        {"cookie", "session=cookie_s3cret"},
        {"mcp-session-id", "session_s3cret"}
      ])

      assert [_rejection] = History.list(kind: :auth_failure)
      refute stored() =~ "s3cret"
    end

    test "has nothing else that an application puts in the event of its own" do
      execute(@rejected, %{system_time: 1}, %{
        reason: :rate_limited,
        status: 429,
        router: MCPRouter,
        path: "/mcp",
        origin: "origin_s3cret",
        conn: "conn_s3cret",
        later: "s3cret"
      })

      execute(@rejected, %{}, %{reason: :banned, status: "s3cret", path: {:s3cret, "s3cret"}})

      assert [
               %{reason: :banned, status: nil, path: nil, origin: nil},
               %{reason: :rate_limited, status: 429, path: "/mcp", origin: nil}
             ] = History.list(kind: :auth_failure)

      refute stored() =~ "s3cret"
    end

    test "doesn't hold on to the request that its origin was in" do
      sent = "https://#{String.duplicate("evil", 30)}.example"
      origin = binary_part(String.duplicate("x", 1_000) <> sent, 1_000, byte_size(sent))
      assert :binary.referenced_byte_size(origin) >= 1_000

      execute(@rejected, %{system_time: 1}, %{
        reason: :origin_not_allowed,
        status: 403,
        path: nil,
        origin: origin
      })

      assert [%{origin: ^origin = kept}] = History.list(kind: :auth_failure)
      assert :binary.referenced_byte_size(kept) < 1_000
    end
  end

  describe "A2A" do
    defp a2a(method, text) do
      message = %{"messageId" => "m1", "role" => "ROLE_USER", "parts" => [%{"text" => text}]}
      params = %{"message" => message}
      body = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}

      :post
      |> Plug.Test.conn("/assistant", JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("a2a-version", "1.0")
      |> Phantom.A2A.Plug.call(Phantom.A2A.Plug.init(router: MCPRouter))
    end

    test "records each request by its method and agent, without its message" do
      a2a("SendMessage", "hello_s3cret")
      sync()
      assert [%{method: "SendMessage", name: "assistant", outcome: :ok} = entry] = History.list()
      assert entry.duration_us > 0
      assert entry.agent_id == "assistant"

      a2a("Nope", "hello_s3cret")
      sync()
      assert [%{method: "Nope", outcome: :jsonrpc_error, error_code: -32601} | _] = History.list()

      assert_raise RuntimeError, fn -> a2a("SendMessage", "explode s3cret") end
      sync()

      assert [%{outcome: :exception, error_class: "RuntimeError", stacktrace: [_ | _]} | _] =
               History.list()

      refute stored() =~ "s3cret"
    end

    test "records each attempt to deliver a push" do
      Application.put_env(:phantom_mcp, :webhook_client, WebhookClient)
      on_exit(fn -> Application.delete_env(:phantom_mcp, :webhook_client) end)
      start_supervised!({WebhookClient, [503, 200, :timeout, 404]})

      config = %Phantom.A2A.PushConfig{
        id: "c1",
        task_id: "t1",
        url: "http://user:url_s3cret@127.0.0.1/hook_s3cret?token=s3cret",
        token: "token_s3cret"
      }

      ref = %Phantom.A2A.TaskRef{router: MCPRouter, agent_id: "assistant", task_id: "t1"}
      done = Phantom.A2A.Task.status(:completed, "message_s3cret")
      event = %{done | task_id: "t1", context_id: "c"}

      log =
        capture_log(fn ->
          for _event <- 1..2, do: Phantom.A2A.Push.deliver_async(config, event, ref)
          eventually(fn -> length(History.list(method: "a2a/push")) == 4 end)
        end)

      assert [
               %{outcome: :delivery_failed, error_code: 404, error_class: "http_4xx"} = gave_up,
               %{outcome: :delivery_failed, error_code: nil, error_class: "timeout"},
               %{outcome: :ok} = delivered,
               %{outcome: :delivery_failed, error_code: 503, error_class: "http_5xx"} = failed
             ] = entries = History.list(task_id: "t1")

      assert %{attempt: 1, retries_left: 1} = failed
      assert %{attempt: 2, retries_left: 0} = delivered
      assert %{attempt: 2, retries_left: 0} = gave_up

      for entry <- entries,
          do:
            assert(%{name: "127.0.0.1", config_id: "c1", update: :status, duration_us: _} = entry)

      refute stored() =~ "s3cret"
      refute log =~ "History"
    end

    test "records an update that's dropped, and what each update is" do
      config = %Phantom.A2A.PushConfig{
        id: "c1",
        task_id: "t1",
        url: "https://hooks.example/hook_s3cret"
      }

      for {event, update} <- [
            {%Phantom.A2A.Task{id: "t1", status: nil}, :task},
            {%Phantom.A2A.Message{message_id: "m1", role: :agent}, :message},
            {%Phantom.A2A.ArtifactUpdate{task_id: "t1", artifact: nil}, :artifact}
          ] do
        Phantom.A2A.Push.dropped(config, event, :queue_full)
        sync()

        assert [
                 %{
                   method: "a2a/push",
                   name: "hooks.example",
                   task_id: "t1",
                   config_id: "c1",
                   outcome: :dropped,
                   error_class: "queue_full",
                   update: ^update
                 }
                 | _
               ] = History.list()
      end

      refute stored() =~ "s3cret"
    end
  end

  describe "a store that fails" do
    defp break_store(broken \\ nil) do
      Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore, broken: broken)
    end

    defp mend_store, do: Application.delete_env(:phantom_mcp_dashboard, :history)

    test "doesn't fail the request or stop capture", %{id: id} do
      break_store()

      log =
        capture_log(fn ->
          post(id, "tools/call", tool("echo", %{"text" => "arg_s3cret"}))
          assert_receive {:message, %{"id" => ^id, "result" => %{"content" => [_]}}}, @wait
          assert_receive {:conn, %{status: 200}}, @wait

          for broken <- [nil, :exit, :error] do
            break_store(broken)
            stop(event())
          end
        end)

      assert log =~ "couldn't record [:phantom, :dispatch, :stop]: RuntimeError"
      assert log =~ "couldn't record [:phantom, :dispatch, :stop]: exit"
      assert log =~ ":disk_full"
      refute log =~ "s3cret"

      mend_store()
      stop(event(%{name: "after"}))
      assert [%{name: "after"}] = History.list()
    end

    test "or is slow doesn't hold up a question, its answer or an exception", %{id: id} do
      session_id = initialize(id)
      break_store({:wait, self()})

      post(id, "tools/call", tool("ask"), session_id: session_id)

      assert_receive {:message, %{"method" => "elicitation/create", "id" => elicitation_id}},
                     @wait

      assert_receive {:store_waits, recorder}, @wait

      answer(session_id, elicitation_id, %{"action" => "decline"})
      assert_receive {:message, %{"id" => ^id, "result" => _}}, @wait

      post("boom #{id}", "tools/call", tool("boom", %{"text" => "this"}))
      assert_receive {:message, %{"id" => "boom " <> _, "error" => _}}, @wait

      # The store has been in its first call all along.
      refute_received {:store_waits, _recorder}

      mend_store()
      send(recorder, :go)
      assert %{outcome: :exception} = entry(name: "boom")
      assert [%{name: "ask"}] = History.list(name: "ask")
    end

    test "or is slow keeps a bounded number of events waiting" do
      break_store({:wait, self()})

      stop = fn name ->
        :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event(%{name: name}))
      end

      log =
        capture_log(fn ->
          stop.("first")
          assert_receive {:store_waits, recorder}, @wait
          for _ <- 1..1_500, do: stop.("waiting")

          mend_store()
          send(recorder, :go)
          sync()
        end)

      assert History.counts() == %{{"tools/call", "waiting"} => 999}
      assert [_before, _after] = String.split(log, "isn't recording some calls")

      stop(event(%{name: "after"}))
      assert [%{name: "after"} | _] = History.list()
    end

    test "or is slow drops the requests turned away long before any call" do
      Application.put_env(:phantom_mcp_dashboard, :history, auth_failures: true)
      stop_supervised!(Recorder)
      start_supervised!(Recorder)
      break_store({:wait, self()})
      turned_away = %{reason: :unauthorized, status: 401, path: nil, origin: nil}

      log =
        capture_log(fn ->
          for _request <- 1..2_000,
              do: :telemetry.execute([:phantom, :plug, :request, :rejected], %{}, turned_away)
        end)

      assert log =~ "isn't recording some requests that were turned away"
      assert log =~ "100 are waiting for it"
      refute log =~ "calls"

      # Every one of these still has a place, though the store hasn't caught up.
      log =
        capture_log(fn ->
          for _call <- 1..1_000,
              do: :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event())
        end)

      refute log =~ "isn't recording"

      # And their own message when they don't.
      log =
        capture_log(fn ->
          for _call <- 1..100,
              do: :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event())
        end)

      assert log =~ "isn't recording some calls"

      assert_receive {:store_waits, recorder}, @wait
      mend_store()
      send(recorder, :go)
      sync()
      # The first was given to the store that broke.
      assert length(History.list(kind: :auth_failure)) == 99
      assert length(History.list()) == 1_000
    end

    test "or is slow drops the other requests long before any call" do
      break_store({:wait, self()})

      stop = fn method ->
        :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event(%{method: method}))
      end

      log = capture_log(fn -> for _request <- 1..2_000, do: stop.("tools/list") end)
      assert log =~ "isn't recording some requests that aren't calls"
      assert log =~ "100 are waiting for it"

      log = capture_log(fn -> for _call <- 1..1_000, do: stop.("tools/call") end)
      refute log =~ "isn't recording"
      assert capture_log(fn -> stop.("tools/call") end) =~ "isn't recording some calls"

      assert_receive {:store_waits, recorder}, @wait
      mend_store()
      send(recorder, :go)
      sync()
      # The first was given to the store that broke.
      assert length(History.list(kind: :request)) == 99
      assert length(History.list()) == 1_000
    end

    test "neither does an event capture can't read" do
      log = capture_log(fn -> stop(%{method: "tools/call", request_id: 1}) end)
      assert log =~ "couldn't record [:phantom, :dispatch, :stop]"

      stop(event())
      assert [_] = History.list()
    end
  end

  test "what's waiting is recorded when the application stops" do
    for n <- 1..50 do
      :telemetry.execute([:phantom, :dispatch, :stop], %{duration: 1}, event(%{name: "#{n}"}))
    end

    stop_supervised!(Recorder)
    assert length(History.list()) == 50
  end

  test "capture goes on after its process is killed" do
    recorder = Process.whereis(Recorder)
    ref = Process.monitor(recorder)
    Process.exit(recorder, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, @wait
    eventually(fn -> Process.whereis(Recorder) not in [nil, recorder] end)
    # It has its name before it attaches, but answers only after.
    sync()

    stop(event())
    assert [_] = History.list()
  end
end
