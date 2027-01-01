defmodule Phantom.StdioTest.WebhookRouter do
  use Phantom.Router, name: "Stdio webhooks", events: [allow_private_webhook_urls: true]

  event("incident.created", emit_only: true, delivery: [:webhook])

  # Over stdio there's no request to authenticate, so the principal is the
  # local user the server runs as.
  def connect(session, _context), do: {:ok, Phantom.Session.put_principal(session, "local")}
end

defmodule Phantom.StdioTest.HeldRouter do
  use Phantom.Router, name: "Stdio held", vsn: "1.0"

  tool :hold, description: "Leaves the answer to the test"

  def hold(_params, session) do
    send(Phantom.StdioTest, {:held, session})
    {:noreply, session}
  end

  @description "Answers before its request is recorded as open"
  resource "held:///now", :now, mime_type: "text/plain"

  # A resource's handler runs in the process that serves the request.
  def now(_params, session) do
    text = Phantom.Resource.text("now", uri: "held:///now", mime_type: "text/plain")
    Phantom.Session.respond(session, Phantom.Resource.response(text))
    {:noreply, session}
  end
end

defmodule Phantom.StdioTest.BadRouter do
  use Phantom.Router,
    name: "Stdio bad",
    vsn: "1.0",
    secret_key_base: String.duplicate("stdio-", 11),
    request_state_salt: "stdio"

  tool :delete, description: "Deletes once confirmed"
  def delete(_params, %{state: :asked} = s), do: {:reply, Phantom.Tool.text("deleted"), s}

  def delete(_params, session) do
    form = Phantom.Elicit.form(%{message: "Sure?", requested_schema: []})
    {:noreply, Phantom.Session.elicit(session, form, state: :asked)}
  end

  tool :progress, description: "Reports progress that isn't UTF-8"

  def progress(_params, session) do
    Phantom.Session.notify_progress(session, 1, 2, <<255>>)
    {:reply, Phantom.Tool.text("done"), session}
  end

  tool :ask_binary, description: "Asks a question that isn't UTF-8"

  def ask_binary(_params, session) do
    form = Phantom.Elicit.form(%{message: <<255>>, requested_schema: []})
    result = Phantom.Session.elicit(session, form, await: true)
    {:reply, Phantom.Tool.text(inspect(result)), session}
  end

  tool :binary, description: "Answers with text that isn't UTF-8"
  def binary(_params, session), do: {:reply, Phantom.Tool.text(<<255>>), session}

  resource "bad:///:id", :bad
  def bad(%{"id" => "binary"}, session), do: {:reply, Phantom.Resource.text(<<255>>), session}
  def bad(%{"id" => "exit"}, _session), do: exit(:timeout)
end

defmodule Phantom.StdioTest do
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Phantom.MockIO

  defp start_stdio(opts \\ []) do
    {:ok, input} = MockIO.start_link()
    {:ok, output} = MockIO.start_link()

    router = Keyword.get(opts, :router, Test.MCP.Router)

    pid =
      start_supervised!(
        {Phantom.Stdio,
         [
           router: router,
           input: input,
           output: output
         ] ++ opts}
      )

    %{input: input, output: output, pid: pid}
  end

  defp send_request(ctx, request) do
    json = JSON.encode!(request)
    MockIO.push_input(ctx.input, json <> "\n")
  end

  defp read_response(ctx) do
    output = MockIO.await_output(ctx.output)

    case parse_responses(output) do
      [response] -> response
      [] -> raise "No response received"
      responses -> raise "Expected 1 response, got #{length(responses)}: #{inspect(responses)}"
    end
  end

  # Sends a ping and drains all output up to and including the pong.
  # This guarantees all preceding async work (casts, notifications) has
  # been processed by the session before returning.
  defp sync(ctx) do
    id = "sync-#{System.unique_integer([:positive])}"
    send_request(ctx, %{jsonrpc: "2.0", id: id, method: "ping"})
    drain_through(ctx, fn r -> r["id"] == id end)
  end

  # Reads output chunks until predicate matches, discarding everything.
  defp drain_through(ctx, predicate) do
    output = MockIO.await_output(ctx.output)

    unless Enum.any?(parse_responses(output), predicate) do
      drain_through(ctx, predicate)
    end
  end

  defp parse_responses(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  # Collects all responses until one matches the predicate.
  defp collect_until(ctx, predicate) do
    output = MockIO.await_output(ctx.output)
    responses = parse_responses(output)

    if Enum.any?(responses, predicate) do
      responses
    else
      responses ++ collect_until(ctx, predicate)
    end
  end

  setup do
    Phantom.Cache.register(Test.MCP.Router)
    :ok
  end

  defp start_webhook_receiver do
    test = self()

    plug = fn conn, _opts ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      [id] = Plug.Conn.get_req_header(conn, "x-mcp-subscription-id")

      case JSON.decode!(body) do
        %{"type" => "verification", "challenge" => challenge} ->
          Plug.Conn.send_resp(conn, 200, JSON.encode!(%{challenge: challenge}))

        message ->
          send(test, {:webhook, message, id})
          Plug.Conn.send_resp(conn, 204, "")
      end
    end

    {:ok, pid} =
      start_supervised({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/hooks"
  end

  defp stop_delivery(nil), do: :ok

  defp stop_delivery(pid),
    do: DynamicSupervisor.terminate_child(Phantom.Event.Supervisor, pid)

  describe "child_spec/1" do
    test "returns a valid child spec" do
      spec = Phantom.Stdio.child_spec(router: Test.MCP.Router)
      assert spec.id == Phantom.Stdio
      assert spec.start == {Phantom.Stdio, :start_link, [[router: Test.MCP.Router]]}
    end
  end

  describe "pubsub:" do
    test "starts and warns that the option is deprecated", ctx do
      Phantom.Test.Warnings.forget_on_exit(ctx.test)
      log = capture_log(fn -> start_stdio(pubsub: ctx.test) end)

      assert log =~ "`pubsub: #{inspect(ctx.test)}` on Phantom.Stdio is deprecated"
      assert log =~ "Phantom 0.11 removes the option"
    end

    test "is not needed, so doesn't warn when left out" do
      refute capture_log(fn -> start_stdio() end) =~ "` on Phantom.Stdio is deprecated"
    end
  end

  describe "initialize handshake" do
    test "responds to initialize request" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-03-26",
          capabilities: %{},
          clientInfo: %{name: "TestClient", version: "1.0"}
        }
      })

      response = read_response(ctx)

      assert response["jsonrpc"] == "2.0"
      assert response["id"] == 1
      assert response["result"]["protocolVersion"] == "2025-03-26"
      assert response["result"]["serverInfo"]["name"] == "Test"
      assert response["result"]["serverInfo"]["version"] == "1.0"
      assert is_map(response["result"]["capabilities"])
    end
  end

  describe "ping" do
    test "responds to ping with pong" do
      ctx = start_stdio()

      send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "ping"})

      response = read_response(ctx)
      assert response["jsonrpc"] == "2.0"
      assert response["id"] == 1
      assert response["result"] == %{}
    end
  end

  describe "MCP 2026-07-28 stateless core" do
    defp modern_meta(extra \\ %{}) do
      Map.merge(
        %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities" => %{}
        },
        extra
      )
    end

    test "normalizes synchronous discovery and tool results" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "server/discover",
        params: %{"_meta" => modern_meta()}
      })

      discovery = read_response(ctx)
      assert discovery["result"]["resultType"] == "complete"
      assert discovery["result"]["ttlMs"] == 0

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{
          "name" => "echo_tool",
          "arguments" => %{"message" => "modern stdio"},
          "_meta" => modern_meta()
        }
      })

      tool = read_response(ctx)
      assert tool["result"]["resultType"] == "complete"
      assert get_in(tool, ["result", "content", Access.at(0), "text"]) == "modern stdio"
    end

    test "streams events until the client cancels" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: "events",
        method: "events/stream",
        params: %{"name" => "test.pinged", "arguments" => %{}, "_meta" => modern_meta()}
      })

      active =
        ctx
        |> collect_until(&(&1["method"] == "notifications/events/active"))
        |> Enum.find(&(&1["method"] == "notifications/events/active"))

      assert active["params"]["_meta"]["io.modelcontextprotocol/subscriptionId"] == "events"

      Phantom.Event.emit(Test.MCP.Router, "test.pinged", event_id: "p1", data: %{n: 1})

      event =
        ctx
        |> collect_until(&(&1["method"] == "notifications/events/event"))
        |> Enum.find(&(&1["method"] == "notifications/events/event"))

      assert %{"eventId" => "p1", "data" => %{"n" => 1}} = event["params"]

      [{stream, _value}] =
        Registry.lookup(Phantom.Event.Registry, {Test.MCP.Router, "test.pinged"})

      ref = Process.monitor(stream)

      send_request(ctx, %{
        jsonrpc: "2.0",
        method: "notifications/cancelled",
        params: %{"requestId" => "events", "_meta" => modern_meta()}
      })

      assert_receive {:DOWN, ^ref, :process, ^stream, _reason}

      # A cancelled request gets no response.
      output = MockIO.get_output(ctx.output)
      refute Enum.any?(parse_responses(output), &(&1["id"] == "events"))
    end

    test "delivers webhook subscriptions" do
      router = Phantom.StdioTest.WebhookRouter
      Phantom.Cache.register(router)
      url = start_webhook_receiver()
      ctx = start_stdio(router: router)

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: "subscribe",
        method: "events/subscribe",
        params: %{
          "name" => "incident.created",
          "arguments" => %{},
          "delivery" => %{
            "mode" => "webhook",
            "url" => url,
            "secret" => "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
          },
          "_meta" => modern_meta()
        }
      })

      assert %{"result" => %{"id" => id}} = read_response(ctx)
      on_exit(fn -> Phantom.Event.Webhook.Delivery.whereis(id) |> stop_delivery() end)

      Phantom.Event.emit(router, "incident.created", event_id: "i1", data: %{})
      assert_receive {:webhook, %{"eventId" => "i1"}, ^id}, 2_000
    end

    test "rejects malformed metadata and removed methods" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "server/discover",
        params: %{
          "_meta" => %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
        }
      })

      assert read_response(ctx)["error"]["code"] == -32602

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 2,
        method: "ping",
        params: %{"_meta" => modern_meta()}
      })

      assert read_response(ctx)["error"]["code"] == -32601
    end

    test "rejects a JSON-RPC batch as one invalid message" do
      ctx = start_stdio()

      send_request(ctx, [
        %{jsonrpc: "2.0", id: 1, method: "server/discover", params: %{"_meta" => modern_meta()}}
      ])

      assert read_response(ctx)["error"]["code"] == -32600
    end
  end

  describe "tools/call" do
    test "calls a tool and returns result" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "echo_tool", arguments: %{message: "hello stdio"}}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["result"]["content"]
      text = hd(response["result"]["content"])
      assert text["type"] == "text"
      assert text["text"] == "hello stdio"
    end

    test "handles tool errors" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "with_error_tool", arguments: %{}}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["result"]["isError"] == true
    end

    test "handles tool exceptions without crashing" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "explode_tool", arguments: %{}}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["error"]
      assert response["error"] == %{"code" => -32603, "message" => "Internal server error"}

      # Process should still be alive
      assert Process.alive?(ctx.pid)
    end
  end

  describe "tools/list" do
    test "lists available tools" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/list",
        params: %{}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      tools = response["result"]["tools"]
      assert is_list(tools)
      tool_names = Enum.map(tools, & &1["name"])
      assert "echo_tool" in tool_names
    end
  end

  describe "prompts/get" do
    test "gets a prompt" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "prompts/get",
        params: %{name: "text_prompt", arguments: %{code: "IO.puts(:hello)"}}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["result"]["messages"]
      messages = response["result"]["messages"]
      assert length(messages) == 2
    end
  end

  describe "resources/read" do
    test "reads a text resource" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "resources/read",
        params: %{uri: "test:///text/42"}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["result"]["contents"]
    end

    test "returns error for unrecognized URI scheme" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "resources/read",
        params: %{uri: "nonexistent:///missing/resource"}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["error"]["code"] == -32602
      assert response["error"]["message"] == "Invalid Params"
    end

    test "returns error for unmatched URI template" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "resources/read",
        params: %{uri: "test:///nonexistent/path"}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert is_nil(response["result"])
      assert response["error"]["code"] == -32002
      assert response["error"]["message"] == "Resource not found"
      assert response["error"]["data"]["uri"] == "test:///nonexistent/path"
    end

    test "returns error when resource handler returns nil" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "resources/read",
        params: %{uri: "test:///unfound/1"}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert is_nil(response["result"])
      assert response["error"]["code"] == -32002
      assert response["error"]["message"] == "Resource not found"
    end

    test "returns error when resource handler raises" do
      ctx = start_stdio()

      stderr =
        capture_io(:stderr, fn ->
          send_request(ctx, %{
            jsonrpc: "2.0",
            id: 1,
            method: "resources/read",
            params: %{uri: "explode:///1"}
          })

          response = read_response(ctx)
          assert response["id"] == 1
          assert response["error"] == %{"code" => -32603, "message" => "Internal server error"}
        end)

      assert stderr =~ ~r/Phantom.Stdio dispatch error: .*boom/
      assert Process.alive?(ctx.pid)
    end
  end

  describe "parse errors" do
    test "handles invalid JSON gracefully" do
      ctx = start_stdio()

      MockIO.push_input(ctx.input, "not valid json\n")

      response = read_response(ctx)
      assert response["error"]
      assert response["error"]["code"] == -32700

      # Process should still be alive
      assert Process.alive?(ctx.pid)
    end

    test "handles invalid JSON-RPC" do
      ctx = start_stdio()

      send_request(ctx, %{not_jsonrpc: true})

      response = read_response(ctx)
      assert response["error"]
      assert response["error"]["code"] == -32600

      assert Process.alive?(ctx.pid)
    end
  end

  describe "notifications" do
    test "does not respond to notifications (no id)" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        method: "notifications/initialized"
      })

      # Use a ping as a barrier — if the notification had produced output
      # it would appear before the pong.
      send_request(ctx, %{jsonrpc: "2.0", id: "barrier", method: "ping"})
      output = MockIO.await_output(ctx.output)
      responses = parse_responses(output)

      assert [%{"id" => "barrier"}] = responses
    end

    test "answers a notification method sent with an id with method not found" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "notifications/cancelled",
        params: %{requestId: 123}
      })

      assert %{"id" => 1, "error" => %{"code" => -32601, "message" => "Method not found"}} =
               read_response(ctx)
    end
  end

  describe "async tool responses" do
    test "handles async tool that responds later" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "async_echo_tool", arguments: %{message: "async hello"}}
      })

      response = read_response(ctx)
      assert response["id"] == 1
      assert response["result"]["content"]
      text = hd(response["result"]["content"])
      assert text["text"] == "async hello"
    end
  end

  test "an answer sent before its request was recorded is written" do
    ctx = start_stdio(router: Phantom.StdioTest.HeldRouter)
    params = %{uri: "held:///now"}
    send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "resources/read", params: params})

    assert %{"id" => 1, "result" => %{"contents" => [%{"text" => "now"}]}} = read_response(ctx)
  end

  describe "an answer to a request that isn't open" do
    setup do
      Process.register(self(), Phantom.StdioTest)
      ctx = start_stdio(router: Phantom.StdioTest.HeldRouter)
      call = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: "hold"}}
      send_request(ctx, call)
      assert_receive {:held, session}, 1_000
      {:ok, ctx: ctx, session: session}
    end

    test "is dropped for an ID the client didn't send", %{ctx: ctx, session: session} do
      for id <- [2, "1"], do: Phantom.Session.respond(session.pid, id, Phantom.Tool.text("no"))
      Phantom.Session.respond_error(session.pid, 2, %{code: -32_000, message: "no"})
      Phantom.Session.respond(session, Phantom.Tool.text("yes"))

      assert [%{"id" => 1, "result" => %{"content" => [%{"text" => "yes"}]}}] =
               responses_before_ping(ctx)
    end

    test "is dropped for a request already answered", %{ctx: ctx, session: session} do
      for text <- ["first", "second"],
          do: Phantom.Session.respond(session, Phantom.Tool.text(text))

      assert [%{"id" => 1, "result" => %{"content" => [%{"text" => "first"}]}}] =
               responses_before_ping(ctx)
    end

    test "is dropped for a cancelled request", %{ctx: ctx, session: session} do
      GenServer.cast(session.pid, {:cancel_request, 1})
      Phantom.Session.respond(session, Phantom.Tool.text("late"))

      assert [] = responses_before_ping(ctx)
    end

    defp responses_before_ping(ctx) do
      # The session has handled what the test sent it, so the ping comes after.
      _ = :sys.get_state(ctx.pid)
      send_request(ctx, %{jsonrpc: "2.0", id: "barrier", method: "ping"})
      responses = collect_until(ctx, &(&1["id"] == "barrier"))
      Enum.reject(responses, &(&1["id"] == "barrier"))
    end
  end

  describe "a server that stays up" do
    setup do
      ctx = start_stdio(router: Phantom.StdioTest.BadRouter)
      %{ctx: ctx, monitor: Process.monitor(ctx.pid)}
    end

    defp refute_down(%{ctx: ctx, monitor: monitor}) do
      sync(ctx)
      refute_received {:DOWN, ^monitor, :process, _pid, _reason}
    end

    for {name, method, params} <- [
          {"a tool's text that isn't UTF-8", "tools/call", %{name: "binary", arguments: %{}}},
          {"a resource's text that isn't UTF-8", "resources/read", %{uri: "bad:///binary"}},
          {"a resource that exits", "resources/read", %{uri: "bad:///exit"}}
        ] do
      @tag :capture_log
      @params params
      test "answers #{name} with an error", %{ctx: ctx} = context do
        capture_io(:stderr, fn ->
          send_request(ctx, %{jsonrpc: "2.0", id: 1, method: unquote(method), params: @params})
          assert %{"id" => 1, "error" => %{"code" => -32603}} = read_response(ctx)
        end)

        refute_down(context)
      end
    end

    @modern %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientInfo" => %{"name" => "test", "version" => "1"},
      "io.modelcontextprotocol/clientCapabilities" => %{"elicitation" => %{}}
    }

    test "asks for each call, whatever was confirmed before", %{ctx: ctx} do
      call = fn id, extra ->
        params = Map.merge(%{name: "delete", arguments: %{}, _meta: @modern}, extra)
        send_request(ctx, %{jsonrpc: "2.0", id: id, method: "tools/call", params: params})
        read_response(ctx)["result"]
      end

      assert %{"resultType" => "input_required", "requestState" => token} = call.(1, %{})
      answers = %{elicitation: %{action: "accept", content: %{}}}
      confirmed = %{requestState: token, inputResponses: answers}
      assert %{"content" => [%{"text" => "deleted"}]} = call.(2, confirmed)
      assert %{"resultType" => "input_required"} = call.(3, %{})
    end

    @tag :capture_log
    test "doesn't ask a question that isn't UTF-8", %{ctx: ctx} = context do
      params = %{protocolVersion: "2025-06-18", capabilities: %{elicitation: %{}}}
      params = Map.put(params, :clientInfo, %{name: "test", version: "1"})
      send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "initialize", params: params})
      assert %{"id" => 1} = read_response(ctx)

      params = %{name: "ask_binary", arguments: %{}}
      send_request(ctx, %{jsonrpc: "2.0", id: 2, method: "tools/call", params: params})

      assert %{"id" => 2, "result" => %{"content" => [%{"text" => ":error"}]}} =
               read_response(ctx)

      refute_down(context)
    end

    test "refuses a log level that doesn't exist", %{ctx: ctx} = context do
      for level <- ["bogus_level_zz", "ok", 5] do
        params = %{level: level}
        send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "logging/setLevel", params: params})
        assert %{"id" => 1, "error" => %{"code" => -32602}} = read_response(ctx)
      end

      refute_down(context)
    end

    @tag :capture_log
    test "drops progress that isn't UTF-8", %{ctx: ctx} = context do
      params = %{name: "progress", arguments: %{}, _meta: %{progressToken: "p"}}
      send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "tools/call", params: params})
      assert %{"id" => 1, "result" => %{"content" => [_]}} = read_response(ctx)
      refute_down(context)
    end

    test "ignores a notification for a resource that exits", %{ctx: ctx} = context do
      send_request(ctx, %{jsonrpc: "2.0", method: "resources/read", params: %{uri: "bad:///exit"}})

      refute_down(context)
    end

    test "takes capabilities of the wrong shape", %{ctx: ctx} = context do
      capabilities = %{"extensions" => 5}
      meta = Map.put(@modern, "io.modelcontextprotocol/clientCapabilities", capabilities)
      params = %{_meta: meta}
      send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "tools/list", params: params})
      assert %{"id" => 1} = read_response(ctx)
      refute_down(context)
    end

    test "answers a line that is only a value with an error", %{ctx: ctx} = context do
      MockIO.push_input(ctx.input, "42\n")
      assert %{"error" => %{"code" => -32600}} = read_response(ctx)
      refute_down(context)
    end
  end

  describe "EOF shutdown" do
    test "shuts down gracefully on EOF" do
      ctx = start_stdio()
      ref = Process.monitor(ctx.pid)

      MockIO.push_eof(ctx.input)

      assert_receive {:DOWN, ^ref, :process, _, reason}, 2000
      assert reason in [:normal, {:shutdown, :eof}]
    end
  end

  describe "sequential requests" do
    test "handles multiple sequential requests" do
      ctx = start_stdio()

      send_request(ctx, %{jsonrpc: "2.0", id: 1, method: "ping"})
      response1 = read_response(ctx)
      assert response1["id"] == 1

      send_request(ctx, %{jsonrpc: "2.0", id: 2, method: "ping"})
      response2 = read_response(ctx)
      assert response2["id"] == 2
    end
  end

  describe "logging" do
    test "logging capability is advertised in initialize response" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-03-26",
          capabilities: %{},
          clientInfo: %{name: "TestClient", version: "1.0"}
        }
      })

      response = read_response(ctx)
      assert response["result"]["capabilities"]["logging"] == %{}
    end

    test "logging/setLevel returns success" do
      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "logging/setLevel",
        params: %{level: "debug"}
      })

      output = MockIO.await_output(ctx.output)
      responses = parse_responses(output)

      assert Enum.any?(responses, fn r ->
               r["id"] == 1 and is_map(r["result"])
             end)
    end

    test "ClientLogger sends notifications/message in stdio" do
      ctx = start_stdio()

      # Set log level to info and sync to ensure it's applied
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "logging/setLevel",
        params: %{level: "info"}
      })

      sync(ctx)

      # Call a tool that uses ClientLogger.log to send a log notification
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 2,
        method: "tools/call",
        params: %{name: "client_log_tool", arguments: %{message: "mcp-log-test-marker"}}
      })

      # The ClientLogger cast is processed after the tool response, so use
      # a barrier to ensure it's flushed.
      before = collect_until(ctx, fn r -> r["id"] == 2 end)
      send_request(ctx, %{jsonrpc: "2.0", id: "log-barrier", method: "ping"})
      after_ = collect_until(ctx, fn r -> r["id"] == "log-barrier" end)
      all_responses = before ++ after_

      assert Enum.any?(all_responses, fn r ->
               r["method"] == "notifications/message" and
                 is_map(r["params"]) and
                 get_in(r, ["params", "data", "message"])
                 |> to_string()
                 |> String.contains?("mcp-log-test-marker")
             end)
    end
  end

  describe "telemetry" do
    test "emits connect event on startup" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :stdio, :connect]])
      ctx = start_stdio()

      assert_receive {[:phantom, :stdio, :connect], ^ref, %{},
                      %{session: _, router: Test.MCP.Router}}

      # cleanup: stop the stdio process so the handler is detached
      stop_supervised!(Phantom.Stdio)
      _ = ctx
    end

    test "emits terminate event on EOF" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :stdio, :terminate]])
      ctx = start_stdio()
      monitor = Process.monitor(ctx.pid)

      MockIO.push_eof(ctx.input)

      assert_receive {[:phantom, :stdio, :terminate], ^ref, %{},
                      %{session: _, router: Test.MCP.Router, reason: :eof}}

      assert_receive {:DOWN, ^monitor, :process, _, _}, 2000
    end

    test "emits exception event on tool crash" do
      # Tool handlers run in their own Task under always-Task-mode, so the
      # exception is surfaced via the generic `[:phantom, :dispatch, :exception]`
      # event rather than a transport-specific one.
      ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :dispatch, :exception]])

      ctx = start_stdio()

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "explode_tool", arguments: %{}}
      })

      assert_receive {[:phantom, :dispatch, :exception], ^ref, %{},
                      %{
                        session: _,
                        reason: %RuntimeError{},
                        stacktrace: _,
                        request: _
                      }}

      # Process should still be alive
      response = read_response(ctx)
      assert response["error"] == %{"code" => -32603, "message" => "Internal server error"}
      assert Process.alive?(ctx.pid)
    end
  end

  describe "connect callback" do
    defmodule RejectRouter do
      use Phantom.Router,
        name: "Reject",
        vsn: "1.0"

      def connect(_session, _auth_info) do
        {:error, "connection rejected"}
      end
    end

    test "handles connect failure" do
      {:ok, input} = MockIO.start_link()
      {:ok, output} = MockIO.start_link()

      Phantom.Cache.register(RejectRouter)

      assert {:error, {"connection rejected", _}} =
               start_supervised(
                 {Phantom.Stdio, router: RejectRouter, input: input, output: output}
               )
    end
  end

  describe "elicitation" do
    defp initialize_with_elicitation(ctx) do
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: "init",
        method: "initialize",
        params: %{
          protocolVersion: "2025-06-18",
          capabilities: %{elicitation: %{}},
          clientInfo: %{name: "TestClient", version: "1.0"}
        }
      })

      drain_through(ctx, fn r -> r["id"] == "init" end)
    end

    test "async elicit — Task spawned in tool emits elicitation and receives response" do
      # Regression: the async stdio elicit path routes response
      # lookup through `Phantom.Tracker.await_request_meta/1`, which
      # is unavailable when the tracker isn't in the supervision
      # tree (default for stdio). Without a local fallback, the
      # response is dropped and the Task times out — meaning the
      # tool never produces a result.
      ctx = start_stdio()
      initialize_with_elicitation(ctx)

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 42,
        method: "tools/call",
        params: %{name: "async_elicit_tool", arguments: %{}}
      })

      elicit =
        find_in_output(ctx, fn r -> r["method"] == "elicitation/create" end, 2_000)

      assert elicit, "expected elicitation/create on output"
      elicit_id = elicit["id"]

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: elicit_id,
        result: %{
          "action" => "accept",
          "content" => %{
            "name" => "Stdio Alice",
            "email" => "alice@stdio.test",
            "role" => "dev"
          }
        }
      })

      result =
        find_in_output(ctx, fn r -> r["id"] == 42 and is_map(r["result"]) end, 2_000)

      assert result, "expected tool result for id=42"
      text = get_in(result, ["result", "content", Access.at(0), "text"])
      assert %{"hello" => "async my name is Stdio Alice"} = JSON.decode!(text)
    end

    test "an error response to an elicitation fails the elicitation" do
      ctx = start_stdio()
      initialize_with_elicitation(ctx)

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 43,
        method: "tools/call",
        params: %{name: "async_elicit_tool", arguments: %{}}
      })

      elicit =
        find_in_output(ctx, fn r -> r["method"] == "elicitation/create" end, 2_000)

      assert elicit, "expected elicitation/create on output"

      send_request(ctx, %{
        jsonrpc: "2.0",
        id: elicit["id"],
        error: %{code: -32603, message: "Client failed to show the form"}
      })

      result =
        find_in_output(ctx, fn r -> r["id"] == 43 and is_map(r["result"]) end, 2_000)

      assert result, "expected tool result for id=43"
      assert result["result"]["isError"] == true
      assert get_in(result, ["result", "content", Access.at(0), "text"]) == "Elicitation failed"
    end
  end

  describe "duplicate request dedup" do
    test "duplicate tools/call while an async tool holds the in-flight claim is rejected" do
      # An async tool returns `{:noreply, session}` and does its
      # work in a spawned Task. The session keeps the in-flight
      # claim held until `Session.respond/2` — so a duplicate
      # `tools/call` that arrives in that window is visible to
      # the dispatch loop and gets rejected.
      ctx = start_stdio()
      initialize_with_elicitation(ctx)

      # First call — returns {:noreply, _} after spawning a Task;
      # the Task will eventually elicit. The in-flight claim is
      # held for the entire duration.
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 7,
        method: "tools/call",
        params: %{name: "async_elicit_tool", arguments: %{}}
      })

      # Wait until we see the elicitation on the wire — proves
      # the Task is running and the in-flight claim is live.
      elicit =
        find_in_output(ctx, fn r -> r["method"] == "elicitation/create" end, 2_000)

      assert elicit, "expected elicitation/create from first call"

      # Duplicate with the same id while the original is in flight
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: 7,
        method: "tools/call",
        params: %{name: "async_elicit_tool", arguments: %{}}
      })

      dup_error =
        find_in_output(ctx, fn r -> r["id"] == 7 and is_map(r["error"]) end, 2_000)

      assert dup_error, "expected duplicate-request error for second call"
      assert dup_error["error"]["code"] == -32600
      assert dup_error["error"]["message"] =~ "Duplicate"

      # Unblock the first call so the session shuts down cleanly
      send_request(ctx, %{
        jsonrpc: "2.0",
        id: elicit["id"],
        result: %{
          "action" => "accept",
          "content" => %{
            "name" => "Stdio Alice",
            "email" => "alice@stdio.test",
            "role" => "dev"
          }
        }
      })

      _ = find_in_output(ctx, fn r -> r["id"] == 7 and is_map(r["result"]) end, 2_000)
    end
  end

  # Polls the mock output until `predicate` matches one of the
  # parsed responses or the timeout fires.
  defp find_in_output(ctx, predicate, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    find_in_output_loop(ctx, predicate, deadline)
  end

  defp find_in_output_loop(ctx, predicate, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      nil
    else
      try do
        output = MockIO.await_output(ctx.output, remaining)

        case Enum.find(parse_responses(output), predicate) do
          nil -> find_in_output_loop(ctx, predicate, deadline)
          found -> found
        end
      catch
        :exit, _ -> nil
      end
    end
  end
end
