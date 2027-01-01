defmodule Phantom.UnsendableAnswerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  defmodule Router do
    use Phantom.Router, name: "UnsendableAnswer", vsn: "1.0"

    def connect(session, %{method: "POST"} = conn) do
      plan = conn |> Plug.Conn.get_req_header("x-plan") |> List.first()
      {:ok, Phantom.Session.assign(session, plan: plan(plan, conn))}
    end

    defp plan(nil, _conn), do: :basic

    tool :binary, description: "Answers with text that isn't UTF-8"
    def binary(_params, session), do: {:reply, Phantom.Tool.text(<<255>>), session}

    resource "unsendable:///:id", :item
    def item(_params, session), do: {:reply, Phantom.Resource.text(<<255>>), session}
  end

  defmodule AgentRouter.Helper do
    use Phantom.A2A.Agent, name: "Helper", description: "Helps"
    def handle_message(_message, ctx), do: {:reply, Phantom.A2A.Message.agent("ok"), ctx}
  end

  defmodule AgentRouter do
    use Phantom.Router, name: "UnsendableAgent", vsn: "1.0"
    agent "helper", __MODULE__.Helper
    def connect(session, %{method: "PUT"}), do: {:ok, session}
  end

  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientInfo" => %{"name" => "test", "version" => "1"},
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  setup context do
    parser = Plug.Parsers.init(parsers: [{:json, json_decoder: JSON}], pass: ["*/*"])
    phantom = Phantom.Plug.init(router: Router, validate_origin: false)
    plug = fn conn, _opts -> conn |> Plug.Parsers.call(parser) |> Phantom.Plug.call(phantom) end
    {:ok, port: listen(context[:server] || Bandit, plug, context.test)}
  end

  defp listen(Bandit, plug, _name) do
    opts = [plug: plug, ip: :loopback, port: 0, startup_log: false]
    {:ok, {_ip, port}} = ThousandIsland.listener_info(start_supervised!({Bandit, opts}))
    port
  end

  defp listen(Plug.Cowboy, plug, name) do
    opts = [plug: {__MODULE__.FunPlug, plug}, scheme: :http]
    start_supervised!({Plug.Cowboy, opts ++ [options: [port: 0, ref: name, ip: {127, 0, 0, 1}]]})
    :ranch.get_port(name)
  end

  defmodule FunPlug do
    def init(fun), do: fun
    def call(conn, fun), do: fun.(conn, [])
  end

  # The bytes, as an HTTP client may hide a malformed response.
  defp post(port, method, name, params, headers \\ []) do
    body =
      JSON.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: method,
        params: Map.put(params, :_meta, @meta)
      })

    headers =
      [
        {"host", "localhost"},
        {"connection", "close"},
        {"content-type", "application/json"},
        {"accept", "application/json, text/event-stream"},
        {"content-length", byte_size(body)},
        {"mcp-protocol-version", "2026-07-28"},
        {"mcp-method", method},
        {"mcp-name", name}
      ] ++ headers

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    lines = Enum.map(headers, fn {key, value} -> "#{key}: #{value}\r\n" end)
    :ok = :gen_tcp.send(socket, ["POST / HTTP/1.1\r\n", lines, "\r\n", body])
    receive_all(socket, "")
  end

  # Until the last chunk, as Cowboy can keep the connection open after that.
  defp receive_all(socket, received) do
    if String.ends_with?(received, "\r\n0\r\n\r\n") do
      :gen_tcp.close(socket)
      received
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, bytes} -> receive_all(socket, received <> bytes)
        {:error, :closed} -> received
      end
    end
  end

  for server <- [Bandit, Plug.Cowboy] do
    @tag :capture_log
    @tag server: server
    test "an answer that isn't UTF-8 is an error in one response from #{inspect(server)}", %{
      port: port
    } do
      for response <- [
            post(port, "tools/call", "binary", %{name: "binary", arguments: %{}}),
            post(port, "resources/read", "unsendable:///1", %{uri: "unsendable:///1"})
          ] do
        assert [_, _] = String.split(response, "HTTP/1.1 ")
        assert response =~ "-32603"
      end
    end
  end

  test "credentials aren't logged when connect/2 has no clause for a request", %{port: port} do
    log =
      capture_log(fn ->
        headers = [{"authorization", "Bearer s3cret"}, {"x-plan", "gold"}]
        post(port, "tools/call", "binary", %{name: "binary", arguments: %{}}, headers)
      end)

    assert log =~ "FunctionClauseError"
    refute log =~ "s3cret"
  end

  test "nor in an A2A agent's request" do
    body = %{"jsonrpc" => "2.0", "id" => 1, "method" => "GetTask", "params" => %{"id" => "1"}}

    conn =
      Plug.Test.conn(:post, "/helper")
      |> Map.merge(%{body_params: body, params: body})
      |> Plug.Conn.put_req_header("authorization", "Bearer s3cret")
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("a2a-version", "1.0")

    opts = Phantom.A2A.Plug.init(router: __MODULE__.AgentRouter, validate_origin: false)

    {exception, stacktrace} =
      try do
        Phantom.A2A.Plug.call(conn, opts)
      rescue
        exception -> {exception, __STACKTRACE__}
      end

    log = Exception.format(:error, exception, stacktrace)
    assert log =~ "FunctionClauseError"
    refute log =~ "s3cret"
  end
end
