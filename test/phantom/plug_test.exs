defmodule Phantom.PlugTest do
  use ExUnit.Case

  import Phantom.TestDispatcher
  import Plug.Conn
  import Plug.Test

  doctest Phantom.Plug

  @cors_opts Phantom.Plug.init(
               router: Test.MCP.Router,
               origins: ["http://localhost:4000"],
               validate_origin: true
             )

  setup do
    start_supervised({Phoenix.PubSub, name: Test.PubSub})
    Phantom.Cache.register(Test.MCP.Router)
    :ok
  end

  describe "plug initialization" do
    test "initializes with valid router" do
      opts = Phantom.Plug.init(router: Test.MCP.Router)
      assert opts[:router] == Test.MCP.Router
      assert opts[:validate_origin] == true
      assert opts[:origins] == ["http://localhost:4000"]
    end
  end

  test "the session keeps the Phoenix endpoint that serves the request" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :plug, :request, :connect]])
    on_exit(fn -> :telemetry.detach(ref) end)

    :post
    |> conn("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})
    |> put_req_header("content-type", "application/json")
    |> put_private(:phoenix_endpoint, Test.Endpoint)
    |> call()

    assert_receive {:conn, %{status: 200}}, 1_000

    assert_received {[:phantom, :plug, :request, :connect], ^ref, _,
                     %{session: %{endpoint: Test.Endpoint}}}
  end

  describe "CORS preflight requests" do
    test "handles valid preflight request" do
      :options
      |> conn("/mcp")
      |> put_req_header("origin", "http://localhost:4000")
      |> call(@cors_opts)

      assert_receive {:conn, conn}
      assert conn.status == 204

      assert get_resp_header(conn, "access-control-allow-origin") == ["http://localhost:4000"]

      assert get_resp_header(conn, "access-control-allow-methods") == [
               "GET, POST, DELETE, OPTIONS"
             ]

      assert get_resp_header(conn, "access-control-allow-credentials") == ["true"]

      allowed_headers =
        String.split(
          get_resp_header(conn, "access-control-allow-headers") |> List.first(),
          ", "
        )

      expose_headers =
        String.split(
          get_resp_header(conn, "access-control-expose-headers") |> List.first(),
          ", "
        )

      assert "content-type" in allowed_headers
      assert "authorization" in allowed_headers
      assert "mcp-session-id" in allowed_headers
      assert "last-event-id" in allowed_headers

      assert "mcp-session-id" in expose_headers
      assert "last-event-id" in expose_headers

      assert conn.halted
    end

    test "rejects preflight with invalid origin" do
      :options
      |> conn("/mcp")
      |> put_req_header("origin", "http://evil.example")
      |> call(@cors_opts)

      assert_receive {:conn, conn}
      assert conn.status == 403
      assert conn.halted

      error = conn.resp_body |> JSON.decode!()
      assert error["error"]["code"] == -32000
      assert error["error"]["message"] == "Origin not allowed"
    end
  end

  describe "CORS headers" do
    test "sets CORS headers for valid origin" do
      request_ping(
        origins: ["http://localhost:4000"],
        validate_origin: true,
        before_call: fn conn ->
          put_req_header(conn, "origin", "http://localhost:4000")
        end
      )

      assert_receive {:conn, conn}
      assert conn.status == 200

      assert get_resp_header(conn, "access-control-allow-origin") == ["http://localhost:4000"]
      assert get_resp_header(conn, "access-control-allow-credentials") == ["true"]

      assert get_resp_header(conn, "access-control-allow-methods") == [
               "GET, POST, DELETE, OPTIONS"
             ]

      allowed_headers =
        String.split(
          get_resp_header(conn, "access-control-allow-headers") |> List.first(),
          ", "
        )

      expose_headers =
        String.split(
          get_resp_header(conn, "access-control-expose-headers") |> List.first(),
          ", "
        )

      assert "content-type" in allowed_headers
      assert "authorization" in allowed_headers
      assert "mcp-session-id" in allowed_headers
      assert "last-event-id" in allowed_headers

      assert "mcp-session-id" in expose_headers
      assert "last-event-id" in expose_headers
    end

    test "does not set CORS headers for invalid origin" do
      request_ping(
        origins: ["http://localhost:4000"],
        validate_origin: true,
        before_call: fn conn ->
          put_req_header(conn, "origin", "http://evil.example")
        end
      )

      assert_receive {:conn, conn}
      assert conn.status == 403
      headers = Enum.map(conn.resp_headers, &elem(&1, 0))

      for header <- ~w[access-control-expose-headers
        access-control-allow-origin
        access-control-allow-credentials
        access-control-allow-methods
        access-control-allow-headers
        access-control-max-age],
          do: assert(header not in headers)
    end
  end

  describe "origin validation" do
    test "allows all origins when validate_origin is false" do
      request_ping(
        origins: ["http://localhost:4000"],
        validate_origin: false,
        before_call: fn conn ->
          put_req_header(conn, "origin", "http://evil.example:4000")
        end
      )

      assert_receive {:conn, conn}
      assert conn.status == 200
    end

    test "validates origin when enabled" do
      request_ping(
        origins: :all,
        validate_origin: true,
        before_call: fn conn ->
          put_req_header(conn, "origin", "http://any-origin.example")
        end
      )

      assert_receive {:conn, conn}
      assert conn.status == 200
    end

    test "rejects a disallowed origin" do
      request_ping(
        origins: ["http://localhost:4000"],
        validate_origin: true,
        before_call: &put_req_header(&1, "origin", "http://evil.example.com")
      )

      assert_receive {:conn, conn}
      assert conn.status == 403
    end

    # Only browsers send Origin, and DNS rebinding needs a browser.
    test "accepts a request without an Origin header" do
      request_ping(origins: ["http://localhost:4000"], validate_origin: true)

      assert_receive {:conn, conn}
      assert conn.status == 200
    end
  end

  def truthy_rejection(_value), do: {:error, :not_allowed}

  describe "host validation" do
    @local_hosts ["localhost", "127.0.0.1", "[::1]"]

    test "rejects a disallowed Host" do
      request_ping(
        hosts: @local_hosts,
        validate_origin: false,
        before_call: &%{&1 | host: "evil.example.com"}
      )

      assert_receive {:conn, conn}
      assert conn.status == 403
      assert JSON.decode!(conn.resp_body)["error"]["message"] == "Host not allowed"
    end

    test "accepts allowed hosts, ignoring case and IPv6 brackets" do
      for host <- ["localhost", "LOCALHOST", "127.0.0.1", "[::1]", "::1"] do
        request_ping(
          hosts: @local_hosts,
          validate_origin: false,
          before_call: &%{&1 | host: host}
        )

        assert_receive {:conn, %{status: 200}}
      end
    end

    test "a host callback must return true, not just a truthy value" do
      request_ping(
        hosts: {__MODULE__, :truthy_rejection, []},
        validate_origin: false,
        before_call: &%{&1 | host: "localhost"}
      )

      assert_receive {:conn, %{status: 403}}
    end

    test "an origin callback must return true, not just a truthy value" do
      request_ping(
        origins: {__MODULE__, :truthy_rejection, []},
        validate_origin: true,
        before_call: &put_req_header(&1, "origin", "http://localhost:4000")
      )

      assert_receive {:conn, %{status: 403}}
    end

    test "accepts any Host by default" do
      request_ping(validate_origin: false, before_call: &%{&1 | host: "mcp.example.com"})

      assert_receive {:conn, %{status: 200}}
    end
  end

  describe "Session.notify/2" do
    test "sends the notification on the session's stream", context do
      session_id = to_string(context.test)
      request_sse_stream(session_id: session_id)
      assert_sse_connected()

      stream_pid = await_session_stream(session_id)
      Phantom.Session.notify(stream_pid, %{jsonrpc: "2.0", method: "notifications/test"})

      assert_notify(%{method: "notifications/test"})
      assert Process.alive?(stream_pid)
    end
  end

  defp await_session_stream(session_id, attempts \\ 50) do
    case Phantom.Tracker.get_session(session_id) do
      pid when is_pid(pid) -> pid
      nil when attempts > 0 -> Process.sleep(10) && await_session_stream(session_id, attempts - 1)
      nil -> flunk("no session stream for #{session_id}")
    end
  end

  describe "cancellation" do
    test "notifications/cancelled ends the request it names", context do
      session_id = to_string(context.test)
      request_tool("hanging_tool", %{}, session_id: session_id, id: 77)
      assert_receive {:plug_conn, :sent}, 1_000
      await_in_flight(session_id, 77)

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        method: "notifications/cancelled",
        params: %{requestId: 77, reason: "user cancelled"}
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:conn, %{status: 202}}, 1_000
      assert_receive {:conn, %{status: 200}}, 1_000
      refute_received {:response, 77, "message", _}
    end

    test "notifications/cancelled in a batch ends the request it names", context do
      session_id = to_string(context.test)
      request_tool("hanging_tool", %{}, session_id: session_id, id: 78)
      assert_receive {:plug_conn, :sent}, 1_000
      await_in_flight(session_id, 78)

      :post
      |> conn(
        "/mcp",
        JSON.encode!([
          %{
            jsonrpc: "2.0",
            method: "notifications/cancelled",
            params: %{requestId: 78, reason: "user cancelled"}
          }
        ])
      )
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:conn, %{status: 202, resp_body: ""}}, 1_000
      assert_receive {:conn, %{status: 200}}, 1_000
      refute_received {:response, 78, "message", _}
    end

    test "notifications/cancelled sent with an id cancels nothing", context do
      session_id = to_string(context.test)
      request_tool("hanging_tool", %{}, session_id: session_id, id: 79)
      assert_receive {:plug_conn, :sent}, 1_000
      await_in_flight(session_id, 79)

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 80,
        method: "notifications/cancelled",
        params: %{requestId: 79, reason: "user cancelled"}
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:response, 80, "message", %{error: %{code: -32601}}}, 1_000
      assert_receive {:conn, %{status: 200}}, 1_000
      refute_receive {:conn, _}, 200
      assert is_pid(Phantom.Tracker.in_flight(session_id, 79))
    end
  end

  describe "stateless cancellation scope" do
    test "only the same principal reaches a listen stream" do
      :ok = Phantom.Tracker.subscribe_listen("alice", "listen:0")

      Phantom.Tracker.cast_listen("bob", "listen:0", :finish)
      refute_receive {:"$gen_cast", :finish}, 100

      Phantom.Tracker.cast_listen("alice", "listen:0", :finish)
      assert_receive {:"$gen_cast", :finish}
    end
  end

  defp await_in_flight(session_id, request_id, attempts \\ 50) do
    cond do
      is_pid(Phantom.Tracker.in_flight(session_id, request_id)) -> :ok
      attempts == 0 -> flunk("request #{request_id} never went in flight")
      true -> Process.sleep(10) && await_in_flight(session_id, request_id, attempts - 1)
    end
  end

  describe "content length validation" do
    test "rejects requests that exceed max_request_size" do
      request_ping(
        validate_origin: false,
        router: Test.MCP.Router,
        max_request_size: 10,
        before_call: fn conn ->
          put_req_header(conn, "content-length", "100")
        end
      )

      assert_receive {:conn, conn}
      assert conn.status == 413

      error = JSON.decode!(conn.resp_body)
      assert error["error"]["code"] == -32600
      assert error["error"]["message"] == "Request too large"
    end

    test "sets correct content-type headers" do
      request_ping()

      assert_receive {:conn, conn}
      assert conn.status == 200

      assert get_resp_header(conn, "content-type") == ["text/event-stream; charset=utf-8"]
    end
  end

  describe "malformed requests" do
    test "handles missing body" do
      :post
      |> conn("/mcp")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 400
      error = JSON.decode!(conn.resp_body)

      assert error["error"]["code"] == -32700
      assert error["error"]["message"] == "Parse error: Invalid JSON"
    end

    test "does not connect after rejecting the request" do
      defmodule UnauthorizedRouter do
        use Phantom.Router, name: "Unauthorized", vsn: "1.0"

        def connect(_session, _conn), do: {:unauthorized, "Bearer"}
      end

      :post
      |> conn("/mcp")
      |> call(router: UnauthorizedRouter)

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["message"] == "Parse error: Invalid JSON"
    end

    test "handles valid JSON-RPC request" do
      request_ping()
      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, _id, _event, %{id: 1, jsonrpc: "2.0", result: %{}}}
    end

    test "returns error for invalid JSON-RPC" do
      :post
      |> conn("/mcp", %{method: "foo", id: 1})
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(conn)
      assert conn.status == 200

      assert_receive {:response, 1, "message", error}
      assert error[:error][:code] == -32600
      assert error[:error][:message] == "Invalid request"
    end

    test "rejects unsupported methods" do
      :put
      |> conn("/mcp")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 405

      assert_receive {_, {405, _headers, body}}
      error = JSON.decode!(body)
      assert error["error"]["code"] == -32601
      assert error["error"]["message"] == "Method not allowed"
    end

    test "handles batch requests" do
      batch = [
        %{jsonrpc: "2.0", method: "ping", id: 1},
        %{
          jsonrpc: "2.0",
          method: "tools/call",
          id: 2,
          params: %{name: "echo_tool", arguments: %{message: "test"}}
        }
      ]

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{}}

      assert_receive {:response, 2, "message",
                      %{result: %{content: [%{text: "test", type: :text}]}}}

      assert_receive {:response, nil, "closed", "finished"}
    end

    test "handles a notification in a batch" do
      batch = [
        %{jsonrpc: "2.0", method: "notifications/initialized"},
        %{jsonrpc: "2.0", method: "ping", id: 1}
      ]

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{result: %{}}}
      assert_receive {:response, nil, "closed", "finished"}
      refute_received {:response, nil, "message", _}
    end

    test "handles a client response in a batch" do
      batch = [
        %{jsonrpc: "2.0", id: "client-response", result: %{}},
        %{jsonrpc: "2.0", method: "ping", id: 1}
      ]

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{result: %{}}}
      assert_receive {:response, nil, "closed", "finished"}
      refute_received {:response, "client-response", _, _}
    end

    test "answers a notification method sent with an id" do
      :post
      |> conn("/mcp", %{jsonrpc: "2.0", method: "notifications/initialized", id: 1})
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{error: %{code: -32601}}}
      assert_receive {:response, nil, "closed", "finished"}
    end

    test "handles batch requests under 2025-03-26" do
      :post
      |> conn("/mcp", JSON.encode!([%{jsonrpc: "2.0", method: "ping", id: 1}]))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2025-03-26")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{result: %{}}}
    end

    for version <- ~w[2025-06-18 2025-11-25] do
      test "rejects batch requests under #{version}" do
        :post
        |> conn("/mcp", JSON.encode!([%{jsonrpc: "2.0", method: "ping", id: 1}]))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("mcp-protocol-version", unquote(version))
        |> call()

        assert_receive {:conn, conn}
        assert conn.status == 400

        error = JSON.decode!(conn.resp_body)
        assert error["error"]["code"] == -32600
        assert error["error"]["message"] == "Batch requests are not supported"
        refute_received {:response, 1, "message", _}
      end
    end

    test "accepts a batch of only notifications and responses with 202" do
      batch = [
        %{jsonrpc: "2.0", method: "notifications/initialized"},
        %{jsonrpc: "2.0", id: "client-response", result: %{}}
      ]

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 202
      assert conn.resp_body == ""
    end

    test "returns 400 when a message in a batch of notifications is not valid JSON-RPC" do
      batch = [
        %{jsonrpc: "2.0", method: "notifications/initialized"},
        %{jsonrpc: "2.0", id: "abc", result: "not a map"}
      ]

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32600
    end

    test "returns 400 when a response is not valid JSON-RPC" do
      :post
      |> conn("/mcp", %{jsonrpc: "2.0", id: "abc", result: "not a map"})
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 400

      error = JSON.decode!(conn.resp_body)
      assert error["error"]["code"] == -32600
    end
  end

  describe "MCP-Protocol-Version header" do
    test "is read in linear time, whatever whitespace it holds" do
      value = "a" <> String.duplicate(" ", 40_000) <> "b"

      {time, _conn} =
        :timer.tc(fn ->
          :post
          |> conn("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})
          |> put_req_header("content-type", "application/json")
          |> put_req_header("mcp-protocol-version", value)
          |> Phantom.Plug.call(Phantom.Plug.init(router: Test.MCP.Router))
        end)

      assert time < 1_000_000
    end

    test "ignores the whitespace around it" do
      :post
      |> conn("/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", " \t 2025-06-18\t ")
      |> call()

      assert_receive {:conn, %{status: 200}}
    end

    test "accepts a supported protocol version" do
      request_ping(before_call: &put_req_header(&1, "mcp-protocol-version", "2025-06-18"))

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", %{result: %{}}}
    end

    test "accepts requests without the header" do
      request_ping()

      assert_receive {:conn, conn}
      assert conn.status == 200
    end

    test "rejects an unsupported protocol version with 400" do
      request_ping(before_call: &put_req_header(&1, "mcp-protocol-version", "1999-01-01"))

      assert_receive {:conn, conn}
      assert conn.status == 400

      error = JSON.decode!(conn.resp_body)
      assert error["error"]["code"] == -32600
      assert error["error"]["message"] == "Unsupported protocol version"
      assert error["error"]["data"]["requested"] == "1999-01-01"
      assert "2025-11-25" in error["error"]["data"]["supported"]
      refute_receive {:response, 1, _, _}
    end

    test "rejects an MCP header that isn't valid UTF-8 before connecting" do
      defmodule InvalidHeaderRouter do
        use Phantom.Router, name: "InvalidHeader", vsn: "1.0"
        def connect(_session, _conn), do: raise("connected")
      end

      for method <- [:get, :post, :delete],
          header <- ["mcp-protocol-version", "mcp-session-id", "mcp-method"] do
        conn =
          method
          |> conn("/mcp", if(method == :post, do: %{jsonrpc: "2.0", method: "ping", id: 1}))
          |> put_req_header("accept", "text/event-stream")
          |> put_req_header(header, <<"a", 0xFF>>)
          |> Phantom.Plug.call(Phantom.Plug.init(router: InvalidHeaderRouter))

        assert conn.status == 400

        assert %{"error" => %{"code" => -32600, "message" => "Invalid header value"}} =
                 JSON.decode!(conn.resp_body)
      end
    end

    test "rejects an unsupported protocol version on GET" do
      :get
      |> conn("/mcp")
      |> put_req_header("accept", "text/event-stream")
      |> put_req_header("mcp-protocol-version", "1999-01-01")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 400
    end
  end

  describe "session ids with validate_session: true" do
    defp initialize_session(session_id) do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{},
          clientInfo: %{name: "Client", version: "1.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:response, 1, "message", %{result: _}}, 500
      assert_receive {:conn, %{status: 200}}, 500
    end

    test "a session the server issued is accepted", context do
      session_id = to_string(context.test)
      initialize_session(session_id)

      request_ping(session_id: session_id, validate_session: true)

      assert_receive {:conn, conn}
      assert conn.status == 200
    end

    test "a POST with an unknown session id returns 404", context do
      request_ping(session_id: to_string(context.test), validate_session: true)

      assert_receive {:conn, conn}, 500
      assert conn.status == 404

      error = JSON.decode!(conn.resp_body)
      assert error["error"]["message"] == "Session not found"
      refute_receive {:response, 1, _, _}
    end

    test "a session whose metadata arrives just after the request is accepted", context do
      session_id = to_string(context.test)

      on_exit(fn -> Phantom.SessionMeta.delete(session_id) end)
      request_until_metadata_arrives(session_id)

      assert response().status == 200
    end

    # Another node's `initialize` reaches this node while the request waits for it. A request
    # that gives up before this process runs is right to answer 404, so another is sent.
    defp request_until_metadata_arrives(session_id, attempts \\ 20) do
      if attempts == 0, do: flunk("the request never waited for its session")
      request = request_ping(session_id: session_id, validate_session: true)

      if !put_metadata_while_waiting(request, session_id) do
        assert response().status == 404
        request_until_metadata_arrives(session_id, attempts - 1)
      end
    end

    # Suspended in its sleep between two lookups, the request can neither look again nor give
    # up until the metadata is there.
    defp put_metadata_while_waiting(request, session_id) do
      if waiting?(request) do
        :erlang.suspend_process(request)
        waiting? = waiting?(request)

        if waiting?,
          do: Phantom.SessionMeta.put(session_id, %{client_info: %{}, client_capabilities: %{}})

        :erlang.resume_process(request)
        waiting? || put_metadata_while_waiting(request, session_id)
      else
        Process.alive?(request) && put_metadata_while_waiting(request, session_id)
      end
    rescue
      # It gave up and exited before it was suspended.
      ArgumentError -> false
    end

    # The request always answers, or its crash ends the test it's linked to.
    defp response do
      receive do
        {:conn, conn} -> conn
      end
    end

    defp waiting?(request),
      do: Process.info(request, :current_function) == {:current_function, {Process, :sleep, 1}}

    test "a GET with an unknown session id returns 404", context do
      request_sse_stream(session_id: to_string(context.test), validate_session: true)

      assert_receive {:conn, conn}, 500
      assert conn.status == 404
    end

    test "a session terminated with DELETE returns 404", context do
      session_id = to_string(context.test)
      initialize_session(session_id)

      :delete
      |> conn("/mcp")
      |> call(session_id: session_id)

      assert_receive {:conn, %{status: status}}
      assert status in [200, 204]

      request_ping(session_id: session_id, validate_session: true)

      assert_receive {:conn, conn}, 500
      assert conn.status == 404
    end

    test "an initialize request is not checked", context do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{},
          clientInfo: %{name: "Client", version: "1.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: to_string(context.test), validate_session: true})

      assert_receive {:conn, conn}
      assert conn.status == 200
    end

    test "an unknown session id is accepted by default", context do
      request_ping(session_id: to_string(context.test))

      assert_receive {:conn, conn}
      assert conn.status == 200
    end
  end

  describe "SSE handling" do
    test "GET request without text/event-stream in Accept returns 406" do
      :get
      |> conn("/mcp")
      |> put_req_header("accept", "application/json")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 406
      error = JSON.decode!(conn.resp_body)
      assert error["error"]["code"] == -32600
    end

    test "GET request that refuses text/event-stream with q=0 returns 406" do
      for accept <- [
            "text/event-stream;q=0",
            "application/json, text/event-stream; q=0.0",
            "text/*;q=0",
            "*/*;q=0.5, text/event-stream;q=0"
          ] do
        :get
        |> conn("/mcp")
        |> put_req_header("accept", accept)
        |> call()

        assert_receive {:conn, conn}
        assert conn.status == 406, "expected 406 for Accept: #{accept}"
      end
    end

    test "GET request accepting text/event-stream with a nonzero q opens a stream" do
      for accept <- ["text/event-stream;q=0.5", "application/json, */*;q=0.1"] do
        :get
        |> conn("/mcp")
        |> put_req_header("accept", accept)
        |> call()

        assert_sse_connected()
      end
    end

    test "GET request accepting any media type opens a stream" do
      :get
      |> conn("/mcp")
      |> put_req_header("accept", "*/*")
      |> call()

      assert_sse_connected()
    end

    test "GET request opens a stream without a PubSub" do
      :get
      |> conn("/mcp")
      |> put_req_header("accept", "text/event-stream")
      |> call(pubsub: nil)

      assert_sse_connected()
    end

    test "GET request tracks connection in Tracker" do
      :get
      |> conn("/mcp")
      |> put_req_header("accept", "text/event-stream")
      |> call()

      assert_sse_connected()
      assert Phantom.Tracker.list_sessions() != []
    end

    test "the initialize stream closes after its response, freeing the session's GET stream" do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{},
          clientInfo: %{name: "Client", version: "1.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: "initialize-closes"})

      assert_receive {:response, 1, "message", %{result: %{protocolVersion: "2025-11-25"}}}
      assert_receive {:conn, %{status: 200}}, 1_000

      request_sse_stream(session_id: "initialize-closes")
      assert_sse_connected()
    end

    # A client that drops its GET stream is not noticed until the next write,
    # so a reconnect must not be refused because of the stale stream.
    test "a second GET on the same session replaces the first stream" do
      session_id = "019dd3d8-0000-0000-0000-000000000001"

      :get
      |> conn("/mcp")
      |> put_req_header("accept", "text/event-stream")
      |> call(session_id: session_id)

      assert_sse_connected()
      [{_, %{pid: first}}] = Phantom.Tracker.list_session_streams(session_id)
      ref = Process.monitor(first)

      :get
      |> conn("/mcp")
      |> put_req_header("accept", "text/event-stream")
      |> call(session_id: session_id)

      assert_receive {:response, nil, "closed", "replaced"}
      assert_receive {:DOWN, ^ref, :process, ^first, _}
      assert_receive {:conn, %{status: 200}}
      assert_receive {:plug_conn, :sent}
      refute_receive {:conn, _}

      assert [{_, %{pid: second}}] = Phantom.Tracker.list_session_streams(session_id)
      assert second != first
    end
  end

  test "handles prompt responses" do
    request_prompt("resource_prompt", id: 1)
    assert_response(1, response)

    assert %{
             description: "A resource prompt",
             messages: [
               %{
                 role: :assistant,
                 content: %{
                   type: :resource,
                   resource: %{
                     uri: "test:///text/321",
                     mimeType: "application/json",
                     text: ~s|{"id":"321"}|
                   }
                 }
               },
               %{role: :user, content: %{type: :text, text: "Wowzers"}}
             ]
           } = response[:result]
  end

  test "handles asyncronous prompt responses" do
    request_prompt("async_resource_prompt", %{}, id: 4)

    assert_response(4, response)

    assert %{
             description: "A resource prompt that has an async read",
             messages: [
               %{
                 role: :assistant,
                 content: %{
                   type: :resource,
                   resource: %{
                     uri: "myapp:///binary/foo",
                     mimeType: "image/png",
                     blob: blob
                   }
                 }
               },
               %{role: :user, content: %{type: :text, text: "Wowzers"}}
             ]
           } = response[:result]

    # Verify it's valid base64 encoded data
    assert is_binary(blob)
    assert {:ok, decoded} = Base.decode64(blob)
    assert File.read!("test/support/fixtures/foo.png") == decoded
  end

  test "handles embedded resource link" do
    request_tool("embedded_resource_link_tool", %{}, id: 42)
    assert_response(42, response)

    assert %{
             content: [
               %{
                 type: :resource_link,
                 description: "An image resource",
                 uri: "myapp:///binary/foo"
               }
             ]
           } = response[:result]
  end

  test "handles asynchronous tool responses" do
    request_tool("async_embedded_resource_tool", %{}, id: 43)
    assert_response(43, response)

    assert %{
             content: [
               %{
                 type: :resource,
                 resource: %{
                   uri: "myapp:///binary/bar",
                   mimeType: "image/png",
                   blob: blob
                 }
               }
             ]
           } = response[:result]

    # Verify it's valid base64 encoded data
    assert is_binary(blob)
    assert {:ok, decoded} = Base.decode64(blob)
    assert File.read!("test/support/fixtures/bar.png") == decoded
  end

  test "handles asynchronous resource responses" do
    request_resource_read("myapp:///binary/bar", id: 2)
    assert_response(2, response)

    assert %{
             contents: [
               %{
                 uri: "myapp:///binary/bar",
                 mimeType: "image/png",
                 blob: blob
               }
             ]
           } = response[:result]

    # Verify it's valid base64 encoded data
    assert is_binary(blob)
    assert {:ok, decoded} = Base.decode64(blob)
    assert File.read!("test/support/fixtures/bar.png") == decoded
  end

  test "handles resource not found for unrecognized URI scheme" do
    # Test reading a resource with a completely unrecognized URI scheme
    not_found_message = %{
      jsonrpc: "2.0",
      method: "resources/read",
      id: 5,
      params: %{uri: "nonexistent:///missing/resource"}
    }

    :post
    |> conn("/mcp", not_found_message)
    |> put_req_header("content-type", "application/json")
    |> call()

    assert_connected(conn)
    assert conn.status == 200

    assert_response(5, response)
    assert response[:jsonrpc] == "2.0"
    assert response[:id] == 5
    assert is_map(response[:error])

    error = response[:error]
    assert error[:code] == -32602
    assert error[:message] == "Invalid Params"
  end

  test "handles resource not found for unmatched URI template" do
    # GH#14: URI matches a known scheme but not a registered template.
    # Should return a JSON-RPC error, not a malformed contents response.
    request_resource_read("test:///nonexistent/path", id: 6)

    assert_response(6, response)
    assert response[:jsonrpc] == "2.0"
    assert response[:id] == 6
    assert is_nil(response[:result])
    assert is_map(response[:error])

    error = response[:error]
    assert error[:code] == -32002
    assert error[:message] == "Resource not found"
    assert error[:data][:uri] == "test:///nonexistent/path"
  end

  test "handles resource handler returning nil" do
    request_resource_read("test:///unfound/1", id: 7)

    assert_response(7, response)
    assert is_nil(response[:result])
    assert response[:error][:code] == -32002
    assert response[:error][:message] == "Resource not found"
  end

  @tag :skip
  test "handles resource handler raising an exception" do
    request_resource_read("explode:///1", id: 8)

    assert_exception_response(8, response, {%RuntimeError{message: "boom"}, _stacktrace})
    assert response[:error][:code] == -32603
  end

  test "handles sending logs", context do
    session_id = to_string(context.test)

    request_sse_stream(session_id: session_id)
    assert_sse_connected()

    request_set_log_level("debug", id: 2, session_id: session_id)
    assert_connected(%{status: 200})
    assert_response(2, %{})

    request_resource_read("myapp:///binary/bar",
      id: 3,
      session_id: session_id
    )

    assert_connected(%{status: 200})
    assert_response(3, _)

    assert_notify(%{
      method: "notifications/message",
      params: %{
        data: %{message: "An info log"},
        logger: "server",
        level: :info
      }
    })
  end

  test "handles resource subscriptions", context do
    session_id = to_string(context.test)

    request_sse_stream(session_id: session_id)
    assert_sse_connected()

    {:ok, uri} = Phantom.Router.resource_uri(Test.MCP.Router, :text_resource, id: 100)

    request_resource_subscribe(uri, id: 2, session_id: session_id)
    assert_connected(_conn)
    assert_response(2, response)
    assert response == %{id: 2, jsonrpc: "2.0", result: %{}}

    Phantom.Tracker.notify_resource_updated(uri)

    assert_notify(%{
      method: "notifications/resources/updated",
      params: %{uri: ^uri}
    })

    request_resource_unsubscribe(uri, id: 3, session_id: session_id)
    assert_connected(_conn)
    assert_response(3, response)
    assert response == %{id: 3, jsonrpc: "2.0", result: %{}}

    Phantom.Tracker.notify_resource_updated(uri)
    refute_receive {:response, nil, "message", %{method: "notifications/resources/updated"}}
  end

  describe "elicitation" do
    defp initialize_with_elicitation(session_id) do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{roots: %{}, sampling: %{}, elicitation: %{}},
          clientInfo: %{name: "TestClient", version: "1.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:response, 1, "message", _}, 500
      assert_receive {:conn, %{status: 200}}, 500
    end

    test "form elicitation round-trip", context do
      session_id = to_string(context.test)

      initialize_with_elicitation(session_id)

      # Call elicit_tool — this blocks until we respond
      request_tool("elicit_tool", %{}, session_id: session_id, id: 42)

      # Receive elicitation request from SSE stream
      assert_receive {:response, elicit_id, "message",
                      %{
                        "method" => "elicitation/create",
                        "params" => %{mode: "form", message: "What is your info?"}
                      }},
                     500

      # Send elicitation response
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: elicit_id,
        result: %{
          "action" => "accept",
          "content" => %{
            "name" => "Alice",
            "email" => "alice@test.com",
            "role" => "dev"
          }
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      # Receive tool result
      assert_response(42, response)
      assert %{result: %{content: [%{type: :text, text: text}]}} = response
      assert %{"hello" => "my name is Alice"} = JSON.decode!(text)
    end

    test "form elicitation with rejected response", context do
      session_id = to_string(context.test)

      request_sse_stream(session_id: session_id)
      assert_sse_connected()
      initialize_with_elicitation(session_id)

      request_tool("elicit_tool", %{}, session_id: session_id, id: 43)

      assert_receive {:response, elicit_id, "message", %{"method" => "elicitation/create"}}

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: elicit_id,
        result: %{"action" => "reject"}
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_response(43, response)
      assert %{result: %{isError: true}} = response
    end

    test "an error response to an elicitation is accepted and fails the elicitation", context do
      session_id = to_string(context.test)
      initialize_with_elicitation(session_id)

      request_tool("elicit_tool", %{}, session_id: session_id, id: 45)

      assert_receive {:response, elicit_id, "message", %{"method" => "elicitation/create"}},
                     500

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: elicit_id,
        error: %{code: -32603, message: "Client failed to show the form"}
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_receive {:conn, %{status: 202}}, 500

      assert_response(45, response)

      assert %{result: %{isError: true, content: [%{text: "Elicitation failed"}]}} =
               response
    end

    test "elicitation without client capability returns fallback", context do
      session_id = to_string(context.test)

      # Initialize WITHOUT elicitation capability
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-11-25",
          capabilities: %{roots: %{}, sampling: %{}},
          clientInfo: %{name: "NoElicitClient", version: "1.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_connected(_conn)
      assert_receive {:response, 1, "message", _}, 500

      request_tool("elicit_tool", %{}, session_id: session_id, id: 2)
      assert_response(2, response)

      assert %{result: %{content: [%{type: :text, text: text}]}} = response
      assert %{"hello" => "my name is Joe Schmoe"} = JSON.decode!(text)
    end

    test "elicitation_required error response" do
      request_tool("elicitation_required_tool", %{}, id: 44)

      assert_receive {:response, 44, "message", response}
      assert response[:error][:code] == -32042
      assert response[:error][:message] == "This request requires more information."

      assert [%{mode: "url", url: url, elicitationId: elicitation_id}] =
               response[:error][:data][:elicitations]

      assert url =~ "/elicitations/#{elicitation_id}"
    end

    test "initialize response advertises elicitation capability" do
      request_initialize()
      assert_connected(_conn)
      assert_receive {:response, 1, "message", response}, 500

      assert %{result: %{capabilities: capabilities}} = response
      assert capabilities[:elicitation] == %{}
    end

    test "form elicitation works after tracked session closes", context do
      session_id = to_string(context.test)
      initialize_with_elicitation(session_id)
      request_sse_stream(session_id: session_id)
      assert_sse_connected()

      [{_key, %{pid: stream_pid}}] = Phantom.Tracker.list_session_streams(session_id)

      Process.unlink(stream_pid)
      Process.exit(stream_pid, :kill)
      Process.sleep(100)
      assert Phantom.Tracker.get_session(session_id) == nil

      request_tool("elicit_tool", %{}, session_id: session_id, id: 50)

      assert_receive {:response, elicit_id, "message", %{"method" => "elicitation/create"}},
                     500

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: elicit_id,
        result: %{
          "action" => "accept",
          "content" => %{"name" => "Bob", "email" => "b@test.com", "role" => "eng"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{session_id: session_id})

      assert_response(50, response)
      assert %{result: %{content: [%{type: :text, text: text}]}} = response
      assert %{"hello" => "my name is Bob"} = JSON.decode!(text)
    end

    test "elicitation response POST returns 202", context do
      session_id = to_string(context.test)
      initialize_with_elicitation(session_id)

      parser =
        Plug.Parsers.init(
          parsers: [{:json, length: 1_000_000}],
          pass: ["application/json"],
          json_decoder: JSON
        )

      opts =
        Phantom.Plug.init(
          router: Test.MCP.Router,
          validate_origin: false
        )

      resp_conn =
        :post
        |> conn("/mcp", %{
          jsonrpc: "2.0",
          id: "fake-elicit-id",
          result: %{"action" => "accept", "content" => %{}}
        })
        |> put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(parser)
        |> put_req_header("mcp-session-id", session_id)
        |> Phantom.Plug.call(opts)

      assert resp_conn.status == 202
    end

    test "notification POST returns 202 with no body", context do
      session_id = to_string(context.test)
      initialize_with_elicitation(session_id)

      parser =
        Plug.Parsers.init(
          parsers: [{:json, length: 1_000_000}],
          pass: ["application/json"],
          json_decoder: JSON
        )

      opts =
        Phantom.Plug.init(
          router: Test.MCP.Router,
          validate_origin: false
        )

      resp_conn =
        :post
        |> conn("/mcp", %{
          jsonrpc: "2.0",
          method: "notifications/initialized"
        })
        |> put_req_header("content-type", "application/json")
        |> Plug.Parsers.call(parser)
        |> put_req_header("mcp-session-id", session_id)
        |> Phantom.Plug.call(opts)

      assert resp_conn.status == 202
      assert resp_conn.resp_body == ""
      refute {"content-type", "text/event-stream"} in resp_conn.resp_headers
    end
  end

  describe "MCP 2026-07-28 routing header validation (SEP-2243)" do
    defp post_stateless(body, headers) do
      params = Map.get(body, :params) || Map.get(body, "params") || %{}
      existing_meta = Map.get(params, :_meta) || Map.get(params, "_meta") || %{}
      meta = Map.merge(stateless_meta(), existing_meta)
      params = params |> Map.delete(:_meta) |> Map.put("_meta", meta)
      body = body |> Map.delete(:params) |> Map.put("params", params)

      headers =
        if Enum.any?(headers, fn {name, _} -> name == "mcp-protocol-version" end),
          do: headers,
          else: [{"mcp-protocol-version", "2026-07-28"} | headers]

      conn =
        :post
        |> conn("/mcp", body)
        |> put_req_header("content-type", "application/json")

      Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
      |> call()
    end

    defp stateless_meta do
      %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    end

    test "legacy protocol requests without routing headers still dispatch" do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{"name" => "echo_tool", "arguments" => %{message: "x"}}
      })
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{result: %{content: _}}}
    end

    test "matching Mcp-Method + Mcp-Name dispatches normally" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{
            "name" => "echo_tool",
            "arguments" => %{message: "ok"},
            "_meta" => stateless_meta()
          }
        },
        [{"mcp-method", "tools/call"}, {"mcp-name", "echo_tool"}]
      )

      assert_connected(_conn)
      assert_receive {:response, 1, "message", %{result: %{content: _}}}
    end

    test "MCP-Protocol-Version header selects stateless core after discovery" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{message: "modern"}}
        },
        [
          {"mcp-protocol-version", "2026-07-28"},
          {"mcp-method", "tools/call"},
          {"mcp-name", "echo_tool"}
        ]
      )

      assert_connected(conn)
      assert get_resp_header(conn, "mcp-session-id") == []

      assert_receive {:response, 2, "message", %{result: %{content: _, resultType: "complete"}}}
    end

    test "server/discover returns the modern negotiation and cache envelope" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 3,
          method: "server/discover",
          params: %{
            "_meta" => %{
              "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
              "io.modelcontextprotocol/clientInfo" => %{
                "name" => "Inspector",
                "version" => "2.4.0"
              },
              "io.modelcontextprotocol/clientCapabilities" => %{}
            }
          }
        },
        [{"mcp-method", "server/discover"}]
      )

      assert_connected(conn)
      assert get_resp_header(conn, "mcp-session-id") == []

      assert_receive {:response, 3, "message",
                      %{
                        result: %{
                          supportedVersions: ["2026-07-28"],
                          resultType: "complete",
                          ttlMs: 0,
                          cacheScope: "private"
                        }
                      }}
    end

    test "modern elicitation_required tuples become input_required results" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 4,
          method: "tools/call",
          params: %{
            "name" => "elicitation_required_tool",
            "arguments" => %{},
            "_meta" => %{
              "io.modelcontextprotocol/clientCapabilities" => %{
                "elicitation" => %{"url" => %{}}
              }
            }
          }
        },
        [
          {"mcp-method", "tools/call"},
          {"mcp-name", "elicitation_required_tool"}
        ]
      )

      assert_connected(_conn)

      assert_receive {:response, 4, "message",
                      %{
                        result: %{
                          resultType: "input_required",
                          inputRequests: %{
                            "elicitation-0" => %{
                              method: "elicitation/create",
                              params: %{mode: "url"}
                            }
                          }
                        }
                      }}
    end

    test "modern notifications remain stateless" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          method: "notifications/cancelled",
          params: %{"requestId" => 123, "reason" => "test"}
        },
        [
          {"mcp-protocol-version", "2026-07-28"},
          {"mcp-method", "notifications/cancelled"}
        ]
      )

      assert_receive {:conn, conn}
      assert conn.status == 202
      assert get_resp_header(conn, "mcp-session-id") == []
    end

    test "notifications/cancelled sent with an id gets method not found and 404" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 7,
          method: "notifications/cancelled",
          params: %{"requestId" => 123, "reason" => "test"}
        },
        [{"mcp-method", "notifications/cancelled"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 404

      assert JSON.decode!(conn.resp_body) == %{
               "jsonrpc" => "2.0",
               "id" => 7,
               "error" => %{"code" => -32601, "message" => "Method not found"}
             }
    end

    test "subscriptions/listen refuses more resources than a stream may have" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 50,
          method: "subscriptions/listen",
          params: %{
            notifications: %{resourceSubscriptions: Enum.map(0..1_000, &"test:///text/#{&1}")}
          }
        },
        [{"mcp-protocol-version", "2026-07-28"}, {"mcp-method", "subscriptions/listen"}]
      )

      assert_receive {:response, 50, "message",
                      %{error: %{code: -32025, data: %{limit: 1_000, requested: 1_001}}}},
                     1_000
    end

    test "subscriptions/listen acknowledges and filters modern notifications" do
      uri = "test:///text/1"
      subscription_id = "listen:0"

      stream_pid =
        post_stateless(
          %{
            jsonrpc: "2.0",
            id: subscription_id,
            method: "subscriptions/listen",
            params: %{
              notifications: %{
                toolsListChanged: true,
                promptsListChanged: false,
                resourcesListChanged: true,
                resourceSubscriptions: [uri]
              }
            }
          },
          [
            {"mcp-protocol-version", "2026-07-28"},
            {"mcp-method", "subscriptions/listen"}
          ]
        )

      assert_notify(%{
        jsonrpc: "2.0",
        method: "notifications/subscriptions/acknowledged",
        params: %{
          notifications: %{
            "toolsListChanged" => true,
            "resourcesListChanged" => true,
            "resourceSubscriptions" => [^uri]
          },
          _meta: %{"io.modelcontextprotocol/subscriptionId" => ^subscription_id}
        }
      })

      Phantom.Tracker.notify_tool_list()

      assert_notify(%{
        jsonrpc: "2.0",
        method: "notifications/tools/list_changed",
        params: %{_meta: %{"io.modelcontextprotocol/subscriptionId" => ^subscription_id}}
      })

      Phantom.Tracker.notify_prompt_list()
      refute_receive {:response, nil, "message", %{method: "notifications/prompts/list_changed"}}

      Phantom.Tracker.notify_resource_list()

      assert_notify(%{
        jsonrpc: "2.0",
        method: "notifications/resources/list_changed",
        params: %{_meta: %{"io.modelcontextprotocol/subscriptionId" => ^subscription_id}}
      })

      Phantom.Tracker.notify_resource_updated(uri)

      assert_notify(%{
        jsonrpc: "2.0",
        method: "notifications/resources/updated",
        params: %{
          uri: ^uri,
          _meta: %{"io.modelcontextprotocol/subscriptionId" => ^subscription_id}
        }
      })

      Phantom.Tracker.notify_resource_updated("test:///text/2")

      refute_receive {:response, nil, "message",
                      %{
                        method: "notifications/resources/updated",
                        params: %{uri: "test:///text/2"}
                      }}

      Phantom.Session.finish(stream_pid)
      assert_receive {:conn, %{status: 200}}
    end

    test "prompts can return input_required and resume with inputResponses" do
      capabilities = %{"elicitation" => %{}}

      meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => capabilities
      }

      headers = [{"mcp-method", "prompts/get"}, {"mcp-name", "input_required_prompt"}]

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 31,
          method: "prompts/get",
          params: %{name: "input_required_prompt", _meta: meta}
        },
        headers
      )

      assert_connected(_conn)

      assert_receive {:response, 31, "message",
                      %{
                        result: %{
                          resultType: "input_required",
                          inputRequests: %{"context" => %{method: "elicitation/create"}}
                        }
                      }}

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 32,
          method: "prompts/get",
          params: %{
            name: "input_required_prompt",
            _meta: meta,
            inputResponses: %{
              "context" => %{"action" => "accept", "content" => %{"context" => "billing"}}
            }
          }
        },
        headers
      )

      assert_connected(_conn)

      assert_receive {:response, 32, "message",
                      %{result: %{messages: [%{content: %{text: "Context: billing"}}]}}}
    end

    test "await: true waits through input_required and answers the follow-up call" do
      meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{"elicitation" => %{}}
      }

      headers = [{"mcp-method", "tools/call"}, {"mcp-name", "await_tool"}]

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 40,
          method: "tools/call",
          params: %{name: "await_tool", _meta: meta}
        },
        headers
      )

      assert_receive {:response, 40, "message",
                      %{result: %{resultType: "input_required", requestState: token}}},
                     1_000

      assert_receive {:conn, %{status: 200}}, 1_000

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 41,
          method: "tools/call",
          params: %{
            name: "await_tool",
            _meta: meta,
            requestState: token,
            inputResponses: %{
              "elicitation" => %{"action" => "accept", "content" => %{"color" => "red"}}
            }
          }
        },
        headers
      )

      assert_receive {:response, 41, "message",
                      %{result: %{content: [%{text: "awaited color=red"}]}}},
                     1_000
    end

    test "a missing client capability is an HTTP 400 error" do
      post_stateless(
        %{jsonrpc: "2.0", id: 30, method: "tools/call", params: %{name: "resume_tool"}},
        [{"mcp-method", "tools/call"}, {"mcp-name", "resume_tool"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert ["application/json" <> _] = get_resp_header(conn, "content-type")

      assert %{
               "id" => 30,
               "error" => %{
                 "code" => -32021,
                 "data" => %{"requiredCapabilities" => %{"elicitation" => %{}}}
               }
             } = JSON.decode!(conn.resp_body)
    end

    test "notifications/cancelled ends the subscriptions/listen stream it names" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: "listen:cancel",
          method: "subscriptions/listen",
          params: %{notifications: %{resourceSubscriptions: ["test:///text/1"]}}
        },
        [{"mcp-method", "subscriptions/listen"}]
      )

      assert_notify(%{method: "notifications/subscriptions/acknowledged"})

      post_stateless(
        %{
          jsonrpc: "2.0",
          method: "notifications/cancelled",
          params: %{"requestId" => "listen:cancel"}
        },
        [{"mcp-method", "notifications/cancelled"}]
      )

      assert_receive {:conn, %{status: 202}}, 1_000
      assert_receive {:conn, %{status: 200}}, 1_000
    end

    test "subscriptions/listen rejects an invalid resource subscription filter" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: "listen:invalid",
          method: "subscriptions/listen",
          params: %{notifications: %{resourceSubscriptions: "test:///text/1"}}
        },
        [
          {"mcp-protocol-version", "2026-07-28"},
          {"mcp-method", "subscriptions/listen"}
        ]
      )

      assert_connected(_conn)

      assert_receive {:response, "listen:invalid", "message",
                      %{error: %{code: -32602, message: "Invalid Params"}}}
    end

    test "modern logging is enabled by the per-request log level metadata" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 21,
          method: "tools/call",
          params: %{
            name: "client_log_tool",
            arguments: %{message: "modern log"},
            _meta: %{"io.modelcontextprotocol/logLevel" => "debug"}
          }
        },
        [
          {"mcp-protocol-version", "2026-07-28"},
          {"mcp-method", "tools/call"},
          {"mcp-name", "client_log_tool"}
        ]
      )

      assert_notify(%{
        method: "notifications/message",
        params: %{data: %{message: "modern log"}, logger: "test", level: :info}
      })

      assert_receive {:response, 21, "message", %{result: %{resultType: "complete"}}}
      refute_receive {:response, nil, "closed", _}
    end

    test "modern logging stays silent when the request does not opt in" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 22,
          method: "tools/call",
          params: %{name: "client_log_tool", arguments: %{message: "do not emit"}}
        },
        [
          {"mcp-protocol-version", "2026-07-28"},
          {"mcp-method", "tools/call"},
          {"mcp-name", "client_log_tool"}
        ]
      )

      assert_receive {:response, 22, "message", %{result: %{resultType: "complete"}}}
      refute_receive {:response, nil, "closed", _}
      refute_receive {:response, nil, "message", %{method: "notifications/message"}}
    end

    test "tasks methods require Mcp-Name to carry the taskId" do
      for method <- ~w[tasks/get tasks/update tasks/cancel] do
        post_stateless(
          %{jsonrpc: "2.0", id: 20, method: method, params: %{"taskId" => "task-1"}},
          [{"mcp-method", method}]
        )

        assert_receive {:conn, conn}
        assert conn.status == 400
        error = JSON.decode!(conn.resp_body)
        assert error["error"]["code"] == -32020
        assert error["error"]["message"] =~ "Mcp-Name"
      end
    end

    test "tasks methods reject an Mcp-Name that is not the taskId" do
      post_stateless(
        %{jsonrpc: "2.0", id: 21, method: "tasks/get", params: %{"taskId" => "task-1"}},
        [{"mcp-method", "tasks/get"}, {"mcp-name", "task-2"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "tasks methods with a matching Mcp-Name reach the router" do
      meta = %{
        "io.modelcontextprotocol/clientCapabilities" => %{
          "extensions" => %{"io.modelcontextprotocol/tasks" => %{}}
        }
      }

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 22,
          method: "tasks/get",
          params: %{"taskId" => "task-1", "_meta" => meta}
        },
        [{"mcp-method", "tasks/get"}, {"mcp-name", "task-1"}]
      )

      assert_connected(_conn)

      assert_receive {:response, 22, "message",
                      %{result: %{taskId: "task-1", status: "working", resultType: "complete"}}}
    end

    test "missing Mcp-Method rejects with 400 + -32020 HeaderMismatch" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 9,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
        },
        [{"mcp-name", "echo_tool"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      error = JSON.decode!(conn.resp_body)
      assert error["error"]["code"] == -32020
      assert error["error"]["message"] =~ "Mcp-Method"
      assert error["id"] == 9
    end

    test "a header that isn't valid UTF-8 rejects with 400 + -32020" do
      for headers <- [
            [{"mcp-method", <<0xFF>>}, {"mcp-name", "echo_tool"}],
            [{"mcp-method", "tools/call"}, {"mcp-name", <<0xFF>>}],
            [{"mcp-method", "tools/call"}, {"mcp-name", "=?base64?/w==?="}]
          ] do
        post_stateless(
          %{
            jsonrpc: "2.0",
            id: 9,
            method: "tools/call",
            params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
          },
          headers
        )

        assert_receive {:conn, conn}
        assert conn.status == 400
        assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
      end
    end

    test "Mcp-Method value mismatch rejects with 400 + -32020" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 10,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
        },
        [{"mcp-method", "prompts/get"}, {"mcp-name", "echo_tool"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "Mcp-Method is case-sensitive: TOOLS/CALL vs tools/call rejects" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 11,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
        },
        [{"mcp-method", "TOOLS/CALL"}, {"mcp-name", "echo_tool"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "tools/call without Mcp-Name rejects" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 12,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
        },
        [{"mcp-method", "tools/call"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "tools/call with mismatched Mcp-Name rejects" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 13,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{}, "_meta" => stateless_meta()}
        },
        [{"mcp-method", "tools/call"}, {"mcp-name", "wrong_tool"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "resources/read Mcp-Name mirrors params.uri" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 14,
          method: "resources/read",
          params: %{"uri" => "test:///nonexistent/path", "_meta" => stateless_meta()}
        },
        [{"mcp-method", "resources/read"}, {"mcp-name", "test:///nonexistent/path"}]
      )

      # The URI doesn't resolve to a real resource, but it should at least pass
      # header validation and reach the dispatcher (which then returns resource_not_found).
      assert_connected(_conn)
      assert_receive {:response, 14, "message", %{error: %{code: code}}}
      # Under stateless protocol, resource_not_found returns -32602 (SEP-2164).
      assert code == -32602
    end

    test "resources/read with mismatched Mcp-Name (different URI) rejects" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 15,
          method: "resources/read",
          params: %{"uri" => "test:///a", "_meta" => stateless_meta()}
        },
        [{"mcp-method", "resources/read"}, {"mcp-name", "test:///b"}]
      )

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "decodes an encoded Mcp-Name before comparing it" do
      encoded_name = "=?base64?#{Base.encode64("echo_tool")}?="

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 16,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{"message" => "encoded"}}
        },
        [{"mcp-method", "tools/call"}, {"mcp-name", encoded_name}]
      )

      assert_connected(_conn)
      assert_receive {:response, 16, "message", %{result: %{content: [%{text: "encoded"}]}}}
    end

    test "ignores whitespace around routing header values" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 17,
          method: "tools/call",
          params: %{"name" => "echo_tool", "arguments" => %{"message" => "padded"}}
        },
        [{"mcp-method", " tools/call\t"}, {"mcp-name", "  echo_tool  "}]
      )

      assert_connected(_conn)
      assert_receive {:response, 17, "message", %{result: %{content: [%{text: "padded"}]}}}
    end

    test "compares a header value without the Base64 suffix literally" do
      tenant = "=?base64?SGVsbG8="

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 18,
          method: "tools/call",
          params: %{"name" => "header_echo_tool", "arguments" => %{"tenant" => tenant}}
        },
        [
          {"mcp-method", "tools/call"},
          {"mcp-name", "header_echo_tool"},
          {"mcp-param-tenant", tenant}
        ]
      )

      assert_connected(_conn)
      assert_receive {:response, 18, "message", %{result: %{content: [_ | _]}}}
    end

    test "validates declared Mcp-Param headers against nested tool arguments" do
      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 161,
          method: "tools/call",
          params: %{"name" => "header_echo_tool", "arguments" => %{"tenant" => "acme"}}
        },
        [
          {"mcp-method", "tools/call"},
          {"mcp-name", "header_echo_tool"},
          {"mcp-param-tenant", "=?base64?#{Base.encode64("acme")}?="}
        ]
      )

      assert_connected(_conn)
      header = "=?base64?#{Base.encode64("acme")}?="
      text = "tenant: acme\nMcp-Param-Tenant: #{header}"
      assert_receive {:response, 161, "message", %{result: %{content: [%{text: ^text}]}}}

      post_stateless(
        %{
          jsonrpc: "2.0",
          id: 162,
          method: "tools/call",
          params: %{"name" => "header_echo_tool", "arguments" => %{"tenant" => "acme"}}
        },
        [{"mcp-method", "tools/call"}, {"mcp-name", "header_echo_tool"}]
      )

      assert_receive {:conn, mismatch}
      assert mismatch.status == 400
      assert JSON.decode!(mismatch.resp_body)["error"]["code"] == -32020
    end

    test "requires namespaced metadata and a matching protocol header" do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 17,
        method: "tools/list",
        params: %{"_meta" => %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}}
      })
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/list")
      |> call()

      assert_receive {:conn, missing_capabilities}
      assert missing_capabilities.status == 400
      assert JSON.decode!(missing_capabilities.resp_body)["error"]["code"] == -32602

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 18,
        method: "tools/list",
        params: %{"_meta" => stateless_meta()}
      })
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2025-11-25")
      |> put_req_header("mcp-method", "tools/list")
      |> call()

      assert_receive {:conn, mismatch}
      assert mismatch.status == 400
      assert JSON.decode!(mismatch.resp_body)["error"]["code"] == -32020
    end

    test "returns UnsupportedProtocolVersion and 404 for unknown modern methods" do
      unsupported_meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2099-01-01",
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 19,
        method: "tools/list",
        params: %{"_meta" => unsupported_meta}
      })
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2099-01-01")
      |> put_req_header("mcp-method", "tools/list")
      |> call()

      assert_receive {:conn, unsupported}
      assert unsupported.status == 400
      unsupported_error = JSON.decode!(unsupported.resp_body)["error"]
      assert unsupported_error["code"] == -32022
      assert unsupported_error["data"]["requested"] == "2099-01-01"

      post_stateless(
        %{jsonrpc: "2.0", id: 20, method: "example/unknown", params: %{}},
        [{"mcp-method", "example/unknown"}]
      )

      assert_receive {:conn, unknown}
      assert unknown.status == 404
      assert JSON.decode!(unknown.resp_body)["error"]["code"] == -32601
    end

    test "rejects modern JSON-RPC batches" do
      :post
      |> conn(
        "/mcp",
        JSON.encode!([
          %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{"_meta" => stateless_meta()}}
        ])
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> call()

      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32600
    end
  end

  describe "initialize protocol version negotiation" do
    defp initialize(session_id, params, headers \\ []) do
      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params:
          Map.merge(%{capabilities: %{}, clientInfo: %{name: "Client", version: "1.0"}}, params)
      })
      |> put_req_header("content-type", "application/json")
      |> then(&Enum.reduce(headers, &1, fn {k, v}, conn -> put_req_header(conn, k, v) end))
      |> call(%{session_id: session_id})

      assert_receive {:response, 1, "message", response}, 500
      assert_receive {:conn, %{status: 200}}, 500
      response
    end

    test "a supported legacy version is agreed as requested", context do
      assert %{result: %{protocolVersion: "2025-06-18"}} =
               initialize(to_string(context.test), %{protocolVersion: "2025-06-18"})
    end

    test "a stateless version is answered with the latest legacy version", context do
      session_id = to_string(context.test)

      assert %{result: %{protocolVersion: "2025-11-25"}} =
               initialize(session_id, %{protocolVersion: "2026-07-28"})

      # The client continues on the negotiated version with legacy requests.
      :post
      |> conn("/mcp", %{jsonrpc: "2.0", method: "tools/list", id: 2})
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2025-11-25")
      |> call(%{session_id: session_id})

      assert_receive {:response, 2, "message", %{result: %{tools: [_ | _]}}}, 500
      assert_receive {:conn, %{status: 200}}, 500
    end

    test "an unknown version is answered with the latest legacy version", context do
      assert %{result: %{protocolVersion: "2025-11-25"}} =
               initialize(to_string(context.test), %{protocolVersion: "2099-01-01"})
    end

    test "a missing version is an invalid params error", context do
      assert %{error: %{code: -32602}} = initialize(to_string(context.test), %{})
    end

    test "a stateless version header on initialize is answered with the latest legacy version",
         context do
      assert %{result: %{protocolVersion: "2025-11-25"}} =
               initialize(to_string(context.test), %{protocolVersion: "2026-07-28"}, [
                 {"mcp-protocol-version", "2026-07-28"},
                 {"mcp-method", "initialize"}
               ])
    end

    test "requests on a negotiated session use the agreed version over the header", context do
      session_id = to_string(context.test)

      assert %{result: %{protocolVersion: "2025-11-25"}} =
               initialize(session_id, %{protocolVersion: "2026-07-28"})

      :post
      |> conn("/mcp", %{jsonrpc: "2.0", method: "tools/list", id: 2})
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/list")
      |> call(%{session_id: session_id})

      assert_receive {:response, 2, "message", %{result: %{tools: [_ | _]}}}, 500
      assert_receive {:conn, %{status: 200}}, 500
    end
  end
end
