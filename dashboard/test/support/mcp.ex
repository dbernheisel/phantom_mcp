defmodule Phantom.DashboardTest.MCP do
  # Sends requests to `Phantom.DashboardTest.MCPRouter` as an MCP client does. The
  # calling process gets each answer as `{:message, payload}`, and then the
  # finished `{:conn, conn}`.
  import Plug.Conn
  import Plug.Test, only: [conn: 3]

  alias Phantom.DashboardTest.{MCPAdapter, MCPRouter}

  @opts Phantom.Plug.init(router: MCPRouter, validate_origin: false)

  def tool(name, args \\ %{}), do: %{"name" => name, "arguments" => args}

  @doc "A request of the older protocol. `opts` has the `:session_id`."
  def post(id, method, params, opts \\ []) do
    send_message(%{"id" => id, "method" => method, "params" => params}, opts)
  end

  @doc """
  A request of MCP 2026-07-28. `opts` has the rest of its `:meta`, an `:mcp_session_id`
  to send as the header that this version no longer has, and the `:principal` who sends it.
  """
  def modern(id, method, params, opts \\ []) do
    meta =
      Map.merge(
        %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities" => %{
            "elicitation" => %{"url" => %{}},
            "extensions" => %{"io.modelcontextprotocol/tasks" => %{}}
          }
        },
        opts[:meta] || %{}
      )

    headers = [
      {"mcp-protocol-version", "2026-07-28"},
      {"mcp-method", method},
      {"mcp-name", params["name"] || params["uri"] || ""}
    ]

    sent = for sent <- List.wrap(opts[:mcp_session_id]), do: {"mcp-session-id", sent}
    by = for principal <- List.wrap(opts[:principal]), do: {"x-principal", principal}
    post(id, method, Map.put(params, "_meta", meta), headers: headers ++ sent ++ by)
  end

  def send_message(message, opts \\ []) do
    test = self()

    headers =
      if id = opts[:session_id], do: [{"mcp-session-id", id}], else: opts[:headers] || []

    %{adapter: {_adapter, state}} = conn = conn(:post, "/mcp", Map.put(message, "jsonrpc", "2.0"))

    conn =
      Enum.reduce(
        [{"content-type", "application/json"} | headers],
        %{conn | adapter: {MCPAdapter, state}},
        fn {name, value}, conn -> put_req_header(conn, name, value) end
      )

    :proc_lib.spawn_link(fn -> send(test, {:conn, Phantom.Plug.call(conn, @opts)}) end)
  end
end
