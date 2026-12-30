defmodule Phantom.RouterTest do
  use ExUnit.Case
  import ExUnit.CaptureLog
  import Phantom.TestDispatcher
  import Plug.Conn
  import Plug.Test

  doctest Phantom.Plug

  setup do
    start_supervised({Phoenix.PubSub, name: Test.PubSub})
    Phantom.Cache.register(Test.MCP.Router)
    :ok
  end

  test "dispatches to tools" do
    request_tool("echo_tool", %{message: "hello world"})

    assert_receive {:conn, conn}
    assert conn.status == 200

    response = %{
      id: 1,
      jsonrpc: "2.0",
      result: %{
        content: [%{text: "hello world", type: :text}]
      }
    }

    assert_receive {:response, _id, _event, ^response}
  end

  test "handles notifications (no id)" do
    :post
    |> conn("/mcp", JSON.encode!(%{jsonrpc: "2.0", method: "notification"}))
    |> put_req_header("content-type", "application/json")
    |> call()

    assert_receive {:conn, conn}
    assert conn.status == 202
    assert conn.resp_body == ""
    refute_receive {:response, nil, "message", _}
  end

  describe ":secret_key_base option" do
    test "defaults to nil when not provided" do
      defmodule Test.NoSecretRouter do
        use Phantom.Router, name: "NoSecret", vsn: "1.0"
      end

      assert Test.NoSecretRouter.__phantom__(:info)[:secret_key_base] == nil
    end

    test "is captured and surfaced on __phantom__(:info)" do
      defmodule Test.WithSecretRouter do
        use Phantom.Router,
          name: "WithSecret",
          vsn: "1.0",
          secret_key_base:
            "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption",
          request_state_salt: "test salt"
      end

      info = Test.WithSecretRouter.__phantom__(:info)

      assert info[:secret_key_base] ==
               "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption"

      assert info[:request_state_salt] == "test salt"
    end

    test "raises at compile time when :secret_key_base is too short" do
      assert_raise ArgumentError, ~r/64 bytes/, fn ->
        defmodule Test.ShortSecretRouter do
          use Phantom.Router,
            name: "ShortSecret",
            vsn: "1.0",
            secret_key_base: "too-short",
            request_state_salt: "test salt"
        end
      end
    end

    test "accepts an MFA, resolved at runtime" do
      defmodule Test.RuntimeSecretRouter do
        use Phantom.Router,
          name: "RuntimeSecret",
          vsn: "1.0",
          secret_key_base: {Application, :fetch_env!, [:phantom_mcp, :unset_secret]},
          request_state_salt: "test salt"
      end

      assert Test.RuntimeSecretRouter.__phantom__(:info)[:secret_key_base] ==
               {Application, :fetch_env!, [:phantom_mcp, :unset_secret]}
    end

    test "raises when an MFA :secret_key_base is set without :request_state_salt" do
      assert_raise ArgumentError, ~r/request_state_salt/, fn ->
        defmodule Test.RuntimeMissingSaltRouter do
          use Phantom.Router,
            name: "RuntimeMissingSalt",
            vsn: "1.0",
            secret_key_base: {Application, :fetch_env!, [:phantom_mcp, :unset_secret]}
        end
      end
    end

    test "raises when :secret_key_base is set without :request_state_salt" do
      assert_raise ArgumentError, ~r/request_state_salt/, fn ->
        defmodule Test.MissingSaltRouter do
          use Phantom.Router,
            name: "MissingSalt",
            vsn: "1.0",
            secret_key_base:
              "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption"
        end
      end
    end
  end

  # `initialize` is session-based, so a 2026-07-28 request is answered with
  # the latest session-based version rather than echoed back.
  test "initialize answers the 2026-07-28 stateless-core version with 2025-11-25" do
    :post
    |> conn("/mcp", %{
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: %{
        protocolVersion: "2026-07-28",
        capabilities: %{},
        clientInfo: %{name: "TestClient", version: "1.0.0"}
      }
    })
    |> put_req_header("content-type", "application/json")
    |> call()

    assert_connected(_conn)
    assert_receive {:response, 1, "message", response}, 500
    assert response[:result][:protocolVersion] == "2025-11-25"
  end

  test "returns error for unknown method" do
    :post
    |> conn("/mcp", JSON.encode!(%{jsonrpc: "2.0", method: "unknown", id: 1}))
    |> put_req_header("content-type", "application/json")
    |> call()

    assert_receive {:conn, conn}
    assert conn.status == 200

    assert_receive {:response, 1, "message", error}
    assert error[:error][:code] == -32601
    assert error[:error][:message] == "Method not found"
  end

  test "handles router errors when there's batched calls" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :dispatch, :exception]])
    on_exit(fn -> :telemetry.detach(ref) end)

    capture_log(fn ->
      :post
      |> conn("/mcp", %{
        "_json" => [
          %{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{"name" => "explode_tool"}
          },
          %{
            jsonrpc: "2.0",
            id: 2,
            method: "tools/call",
            params: %{"name" => "explode_tool"}
          }
        ]
      })
      |> put_req_header("content-type", "application/json")
      |> call()

      assert_receive {:response, 1, "message", error_1}
      assert_receive {:response, 2, "message", error_2}
      assert_receive {[:phantom, :dispatch, :exception], ^ref, _, %{reason: exception_1}}
      assert_receive {[:phantom, :dispatch, :exception], ^ref, _, %{reason: exception_2}}

      assert %{error: %{code: -32603, message: "Internal server error"}, id: 1, jsonrpc: "2.0"} =
               error_1

      assert %{error: %{code: -32603, message: "Internal server error"}, id: 2, jsonrpc: "2.0"} =
               error_2

      assert %RuntimeError{message: "boom"} = exception_1
      assert %RuntimeError{message: "boom"} = exception_2
    end)
  end

  test "a handler's exception is logged, and its message doesn't reach the client" do
    for {request, id} <- [
          {&request_tool("explode_tool", %{}, id: &1), 21},
          {&request_prompt("explode_prompt", %{}, id: &1), 22}
        ] do
      log =
        capture_log(fn ->
          request.(id)
          assert_receive {:response, ^id, "message", %{error: error}}
          assert error == %{code: -32603, message: "Internal server error"}
        end)

      assert log =~ "(RuntimeError) boom"
      assert log =~ "test/support/app/mcp/router.ex"
    end
  end

  test "a resource handler's exception is raised, and its message doesn't reach the client" do
    Process.flag(:trap_exit, true)

    log =
      capture_log(fn ->
        pid = request_resource_read("explode:///1", id: 23)
        assert_receive {:response, 23, "message", %{error: error}}
        assert error == %{code: -32603, message: "Internal server error"}
        assert_receive {:EXIT, ^pid, {_exception, _stacktrace}}
      end)

    assert log =~ "(RuntimeError) boom"
  end

  test "handles router errors when there's a single request" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :dispatch, :exception]])
    on_exit(fn -> :telemetry.detach(ref) end)

    capture_log(fn ->
      request_tool("explode_tool", %{}, id: 4)

      assert_receive {:response, 4, "message", error}
      assert_receive {[:phantom, :dispatch, :exception], ^ref, _, %{reason: exception}}

      assert %{error: %{code: -32603, message: "Internal server error"}, id: 4, jsonrpc: "2.0"} =
               error

      assert %RuntimeError{message: "boom"} = exception
    end)
  end

  describe "resource URI matching" do
    test "routes the requested resource to the correct remote handler" do
      request_resource_read("test:///text/many/1")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               result: %{contents: contents}
             } = response

      assert %{
               uri: "test:///text/many/1",
               mimeType: "text/plain",
               text: "1"
             } in contents

      assert length(contents) == 10
    end

    test "routes the requested resource to the correct function handler" do
      request_resource_read("test:///text/1")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               result: %{
                 contents: [
                   %{
                     uri: "test:///text/1",
                     text: ~S|{"id":"1"}|
                   }
                 ]
               }
             } = response
    end
  end

  describe "resource completion" do
    test "finds resource template by URI for completion" do
      request_resource_complete("myapp:///binary/{id}", arg: "id", value: "bar")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               result: %{completion: %{values: values}}
             } = response

      assert "foo" in values
      assert "bar" in values
    end

    test "matches resource template with different path segment" do
      request_resource_complete("myapp:///binary/{id}", arg: "id", value: "test")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               result: %{completion: %{values: values}}
             } = response

      assert "foo" in values
      assert "bar" in values
    end

    test "returns error for non-matching URI scheme" do
      request_resource_complete("otherapp:///binary/{id}", arg: "id", value: "baz")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               error: error
             } = response

      assert error[:code] == -32602
      assert error[:message] == "Invalid Params"
    end

    test "returns error for non-matching URI path" do
      request_resource_complete("myapp:///text/{id}", arg: "id", value: "baz")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               error: error
             } = response

      assert error[:code] == -32602
      assert error[:message] == "Invalid Params"
    end

    test "matches nested path resource template" do
      request_resource_complete("test:///text/{id}", arg: "id", value: "456")

      assert_receive {:conn, conn}
      assert conn.status == 200
      assert_receive {:response, 1, "message", response}

      assert %{
               jsonrpc: "2.0",
               id: 1,
               result: %{completion: %{values: values}}
             } = response

      assert is_list(values)
    end
  end

  describe "authentication" do
    defmodule Test.UnauthorizedRouter do
      @instructions """
      A test MCP router that requires authentication and returns unauthorized responses.
      """

      use Phantom.Router,
        name: "UnauthorizedTest",
        vsn: "1.0",
        validate_origin: false,
        instructions: @instructions

      @doc """
      Connect callback that always returns unauthorized with WWW-Authenticate header
      """
      def connect(_session, _headers) do
        www_authenticate = %{
          method: "Bearer",
          realm: "mcp-server",
          scope: "read write"
        }

        {:unauthorized, www_authenticate}
      end
    end

    test "connect callback responds with unauthorized and www-authenticate header (map format)" do
      Phantom.Cache.register(Test.UnauthorizedRouter)

      :post
      |> conn("/mcp", %{jsonrpc: "2.0", method: "ping", id: 1})
      |> put_req_header("content-type", "application/json")
      |> call(router: Test.UnauthorizedRouter)

      assert_receive {:conn, conn}
      assert conn.status == 401

      # Verify WWW-Authenticate header is present and properly formatted
      [www_auth_header] = get_resp_header(conn, "www-authenticate")
      assert www_auth_header =~ "Bearer"
      assert www_auth_header =~ ~s|realm="mcp-server"|
      assert www_auth_header =~ ~s|scope="read write"|

      # Verify the response body contains the correct error
      response_body = JSON.decode!(conn.resp_body)
      assert response_body["error"]["code"] == -32000
      assert response_body["error"]["message"] == "Unauthorized"
      assert response_body["jsonrpc"] == "2.0"
      # ID may be nil in error responses during connection phase
      refute response_body["id"]
    end

    test "connect callback responds with unauthorized and www-authenticate header (string format)" do
      # Create a router that returns a string www-authenticate header
      defmodule Test.UnauthorizedStringRouter do
        use Phantom.Router,
          name: "UnauthorizedStringTest",
          vsn: "1.0",
          validate_origin: false,
          instructions: "Test router with string www-authenticate"

        def connect(_session, _headers) do
          {:unauthorized, "Bearer realm=\"string-test\", scope=\"read\""}
        end
      end

      Phantom.Cache.register(Test.UnauthorizedStringRouter)

      :post
      |> conn("/mcp", %{
        jsonrpc: "2.0",
        method: "initialize",
        id: 2,
        params: %{
          protocolVersion: "2024-11-05",
          capabilities: %{},
          clientInfo: %{name: "TestClient", version: "1.0.0"}
        }
      })
      |> put_req_header("content-type", "application/json")
      |> call(router: Test.UnauthorizedStringRouter)

      assert_receive {:conn, conn}
      assert conn.status == 401

      # Verify string WWW-Authenticate header
      [www_auth_header] = get_resp_header(conn, "www-authenticate")
      assert www_auth_header == "Bearer realm=\"string-test\", scope=\"read\""

      # Verify error response
      response_body = JSON.decode!(conn.resp_body)
      assert response_body["error"]["code"] == -32000
      assert response_body["error"]["message"] == "Unauthorized"
      # ID may be nil in error responses during connection phase
      refute response_body["id"]
    end
  end

  describe "session termination" do
    defmodule Test.TerminatedSessionRouter do
      use Phantom.Router, name: "TerminatedSessionTest", vsn: "1.0"

      def connect(%{id: "terminated"}, _conn), do: {:not_found, "Session terminated"}
      def connect(session, _conn), do: {:ok, session}
    end

    test "connect callback responds with not found for a terminated session" do
      Phantom.Cache.register(Test.TerminatedSessionRouter)

      :post
      |> conn("/mcp", %{jsonrpc: "2.0", method: "tools/list", id: 3, params: %{}})
      |> put_req_header("content-type", "application/json")
      |> call(router: Test.TerminatedSessionRouter, session_id: "terminated")

      assert_receive {:conn, conn}
      assert conn.status == 404
      assert JSON.decode!(conn.resp_body)["error"]["message"] == "Session terminated"
    end
  end

  describe "inline elicitation" do
    test "await: true returns the client's response to the handler" do
      Phantom.Test.expect_elicit(fn _elicit ->
        {:ok, %{"action" => "accept", "content" => %{"color" => "red"}}}
      end)

      Test.MCP.Router
      |> Phantom.Test.build_session()
      |> Phantom.Test.call_tool(:await_tool, %{})
      |> Phantom.Test.assert_tool_text("awaited color=red")
    end
  end

  describe "elicitation re-entry" do
    test "a legacy session resumes the handler with the accepted content" do
      session = Phantom.Test.build_session(Test.MCP.Router)
      elicitations = :counters.new(1, [])

      Phantom.Test.expect_elicit(fn _elicit ->
        :counters.add(elicitations, 1, 1)
        {:ok, %{"action" => "accept", "content" => %{"name" => "Ada"}}}
      end)

      session
      |> Phantom.Test.call_tool(:resume_tool, %{"origin" => "legacy"})
      |> Phantom.Test.assert_tool_text("resumed name=Ada origin=legacy")

      assert :counters.get(elicitations, 1) == 1
    end
  end
end
