# Installs Phantom in an empty project with the Phoenix version given, and uses
# what calls Phoenix. The project's own suite runs on one version only.
#
#     elixir test/smoke/phoenix.exs "~> 1.6.15"

[phoenix] = System.argv()

Mix.install(
  [
    {:phantom_mcp, path: Path.expand("../..", __DIR__)},
    {:phoenix, phoenix},
    {:phoenix_live_view, "~> 1.0"},
    {:jason, "~> 1.0"}
  ],
  force: true
)

ExUnit.start()

defmodule Smoke.MCP do
  use Phantom.Router, name: "Smoke", vsn: "1.0"

  def connect(session, conn) do
    if Plug.Conn.get_req_header(conn, "authorization") == [],
      do: {:unauthorized, "Bearer"},
      else: {:ok, session}
  end
end

defmodule Smoke.PageController do
  use Phoenix.Controller, formats: []

  def show(conn, _params), do: text(conn, "page")
end

defmodule Smoke.Router do
  use Phoenix.Router

  get "/pages/:id", Smoke.PageController, :show
  get "/pages/new", Smoke.PageController, :show
  forward "/mcp", Phantom.Plug, router: Smoke.MCP
end

defmodule Smoke.Layouts do
  use Phoenix.Component

  def root(assigns), do: ~H"<body>{@inner_content}</body>"
  def app(assigns), do: ~H"<main>{@inner_content}</main>"
end

defmodule Smoke.App do
  use Phantom.App

  def render(_assigns), do: "<h1>Plain</h1>"
end

defmodule Smoke.LayoutApp do
  use Phantom.App
  use Phoenix.Component
  import Phoenix.Controller, only: [put_root_layout: 2, put_layout: 2]

  plug :put_root_layout, {Smoke.Layouts, :root}
  plug :put_layout, {Smoke.Layouts, :app}

  def render(assigns), do: ~H"<h1>Nested</h1>"
end

defmodule Smoke.PhoenixTest do
  use ExUnit.Case
  import Plug.Test
  import Plug.Conn

  @rejected [:phantom, :plug, :request, :rejected]

  test "a refused request is answered, and reported with the path it's mounted at" do
    ref = :telemetry_test.attach_event_handlers(self(), [@rejected])

    assert post([{"origin", "https://evil.example"}]).status == 403
    assert_received {@rejected, ^ref, _, %{reason: :origin_not_allowed, path: path}}
    assert path in ["/mcp", "/…"]

    assert %{status: 401} = conn = post([])
    assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
  end

  test "an app renders without a layout" do
    assert html(Smoke.App) == "<h1>Plain</h1>"
  end

  test "an app renders in its layouts" do
    assert html(Smoke.LayoutApp) == "<body><main><h1>Nested</h1></main></body>"
  end

  test "runtime_phoenix finds a route that no request reaches" do
    Phantom.Test.start(router: Smoke.MCP)
    session = Phantom.Test.build_session(Smoke.MCP)

    assert {:reply, %{structuredContent: %{rows: rows, errors: []}}, _session} =
             Phantom.Tools.Runtime.runtime_phoenix(%{"show" => "unreachable_routes"}, session)

    assert [%{path: "/pages/new"}] = rows
  end

  defp post(headers) do
    conn = conn(:post, "/mcp", %{jsonrpc: "2.0", id: 1, method: "ping"})

    [{"content-type", "application/json"} | headers]
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> Smoke.Router.call(Smoke.Router.init([]))
  end

  defp html(app) do
    {:reply, %{contents: [%{text: html}]}, _session} =
      app.__phantom_app__(%{}, Phantom.Session.new("smoke"))

    html
  end
end
