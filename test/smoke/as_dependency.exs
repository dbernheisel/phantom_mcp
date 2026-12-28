# Installs Phantom as the only dependency of an empty project, with none of
# its optional dependencies, and sends it requests. The project's own suite
# can't show this: its dev and test dependencies load some optional ones.
#
#     elixir test/smoke/as_dependency.exs

Mix.install([{:phantom_mcp, path: Path.expand("../..", __DIR__)}], force: true)

ExUnit.start()

defmodule Smoke.Telemetry do
  # What Telemetry.Metrics.counter/2 returns, since it isn't a dependency here.
  def metrics do
    [
      %{
        __struct__: Telemetry.Metrics.Counter,
        name: [:smoke, :stop, :count],
        event_name: [:smoke, :stop],
        measurement: :count,
        tags: [:route],
        tag_values: &Function.identity/1,
        keep: nil,
        unit: :unit
      }
    ]
  end
end

defmodule Smoke.Router do
  use Phantom.Router,
    name: "Smoke",
    vsn: "1.0",
    secret_key_base: String.duplicate("k", 64),
    request_state_salt: "smoke"

  tool :echo, description: "Echo the text back" do
    field :text, :string, required: true
  end

  def echo(%{"text" => text}, session), do: {:reply, Phantom.Tool.text(text), session}

  resource "smoke:///notes/:id", :note, mime_type: "text/plain"

  def note(%{"id" => id}, session), do: {:reply, Phantom.Resource.text("note #{id}"), session}

  mount_runtime_tools only: [
                        :runtime_phoenix,
                        :runtime_telemetry,
                        :runtime_oban,
                        :runtime_broadway,
                        :runtime_db_stats,
                        runtime_metrics: [metrics: Smoke.Telemetry]
                      ]
end

defmodule Smoke.Endpoint do
  use Plug.Builder

  plug Plug.Parsers,
    parsers: [{:json, length: 1_000_000}],
    pass: ["application/json"],
    json_decoder: JSON

  plug Phantom.Plug, router: Smoke.Router
end

defmodule Smoke.AsDependencyTest do
  use ExUnit.Case
  import Plug.Test
  import Plug.Conn

  @optional [
    Phoenix.Router,
    Phoenix.PubSub,
    Mint.HTTP,
    Req,
    :yamerl,
    Oban,
    Broadway,
    Ecto,
    Telemetry.Metrics
  ]

  test "no optional dependency is loaded" do
    assert Enum.reject(@optional, &Code.ensure_loaded?/1) == @optional
  end

  test "initialize advertises resource subscriptions, then a tool answers" do
    conn =
      post_json(%{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{
          protocolVersion: "2025-06-18",
          capabilities: %{},
          clientInfo: %{name: "smoke", version: "1"}
        }
      })

    assert conn.status == 200
    assert [session_id] = get_resp_header(conn, "mcp-session-id")
    assert %{"result" => %{"capabilities" => capabilities}} = body(conn)
    assert %{"resources" => %{"subscribe" => true}} = capabilities

    conn =
      post_json(
        %{
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: %{name: "echo", arguments: %{text: "hi"}}
        },
        session_id
      )

    assert %{"result" => %{"content" => [%{"text" => "hi"}]}} = body(conn)
  end

  test "a stateless request calls a tool" do
    conn =
      :post
      |> conn(
        "/",
        JSON.encode!(%{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{
            name: "echo",
            arguments: %{text: "stateless"},
            _meta: %{
              "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
              "io.modelcontextprotocol/clientCapabilities" => %{}
            }
          }
        })
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/call")
      |> put_req_header("mcp-name", "echo")
      |> call()

    assert %{"result" => %{"content" => [%{"text" => "stateless"}]}} = body(conn)
  end

  test "Phantom.Test calls a tool" do
    Phantom.Test.start(router: Smoke.Router)

    Smoke.Router
    |> Phantom.Test.build_session()
    |> Phantom.Test.call_tool(:echo, %{text: "test"})
    |> Phantom.Test.assert_tool_text("test")
  end

  # As a node without Phoenix answers a call from one that has it.
  test "runtime_phoenix says Phoenix isn't loaded" do
    Phantom.Test.start(router: Smoke.Router)
    session = Phantom.Test.build_session(Smoke.Router)

    for show <- ~w[endpoints unreachable_routes live_views channels pubsub] do
      assert {:reply, %{structuredContent: %{rows: [], errors: [], notes: [note]}}, _session} =
               Phantom.Tools.Runtime.runtime_phoenix(%{"show" => show}, session)

      assert note =~ "isn't loaded"
    end
  end

  test "runtime_db_stats says no repo is running" do
    Phantom.Test.start(router: Smoke.Router)
    session = Phantom.Test.build_session(Smoke.Router)

    assert {:reply, %{structuredContent: %{rows: [], errors: [], notes: [note]}}, _session} =
             Phantom.Tools.Runtime.runtime_db_stats(%{"show" => "table_size"}, session)

    assert note =~ "No Ecto SQL repo is running"
  end

  test "runtime_telemetry listens without the libraries it knows" do
    Phantom.Test.start(router: Smoke.Router)
    session = Phantom.Test.build_session(Smoke.Router)

    assert %{structuredContent: %{rows: [], errors: [], notes: []}} =
             Phantom.Test.call_tool(session, :runtime_telemetry, %{window_ms: 10})

    assert %{structuredContent: %{rows: [], errors: [], notes: [note]}} =
             Phantom.Test.call_tool(session, :runtime_telemetry, %{show: "ecto", window_ms: 10})

    assert note =~ "No Ecto SQL repo is running"
  end

  test "runtime_metrics reads metrics without Phoenix or LiveDashboard" do
    Phantom.Test.start(router: Smoke.Router)
    session = Phantom.Test.build_session(Smoke.Router)
    start_supervised!({Phantom.Tools.Runtime.MetricsBuffer, metrics: Smoke.Telemetry})
    :telemetry.execute([:smoke, :stop], %{}, %{route: "/a"})

    assert %{structuredContent: %{rows: [row], errors: [], notes: []}} =
             Phantom.Test.call_tool(session, :runtime_metrics, %{})

    assert %{name: "smoke.stop.count", type: "counter", tags: %{"route" => "/a"}} = row
  end

  test "tools whose dependencies are missing aren't mounted, even when named" do
    assert Smoke.Router.__phantom__(:info).tools |> Enum.map(& &1.name) |> Enum.sort() ==
             ~w[echo runtime_metrics runtime_telemetry]

    refute function_exported?(Smoke.Router, :runtime_oban, 2)
    refute function_exported?(Smoke.Router, :runtime_broadway, 2)
    refute function_exported?(Smoke.Router, :runtime_db_stats, 2)
    refute function_exported?(Smoke.Router, :runtime_phoenix, 2)
  end

  defp post_json(body, session_id \\ nil) do
    conn =
      :post
      |> conn("/", JSON.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn = if session_id, do: put_req_header(conn, "mcp-session-id", session_id), else: conn
    call(conn)
  end

  # Phantom.Plug runs the request as a gen_server, which needs a process
  # started by proc_lib, as a web server's are.
  defp call(conn) do
    test = self()
    :proc_lib.spawn_link(fn -> send(test, {:conn, Smoke.Endpoint.call(conn, [])}) end)
    assert_receive {:conn, conn}, 5_000
    conn
  end

  # The response is JSON, or one SSE event.
  defp body(conn) do
    case get_resp_header(conn, "content-type") do
      ["application/json" <> _] ->
        JSON.decode!(conn.resp_body)

      _ ->
        conn.resp_body
        |> String.split("\n")
        |> Enum.find_value(fn
          "data: " <> json -> JSON.decode!(json)
          _ -> nil
        end)
    end
  end
end
