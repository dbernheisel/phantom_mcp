defmodule Phantom.PlugRejectedTest do
  # Telemetry handlers are global.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  defmodule Gate do
    use Phantom.Router, name: "Gate", vsn: "1.0"

    def connect(session, conn) do
      case get_req_header(conn, "x-answer") do
        ["unauthorized"] -> {:unauthorized, "Bearer realm=\"answer_s3cret\""}
        ["forbidden"] -> {:forbidden, "answer_s3cret"}
        ["not_found"] -> {:not_found, "answer_s3cret"}
        ["error"] -> {:error, "answer_s3cret"}
        [] -> {:ok, session}
      end
    end
  end

  defmodule Nested do
    use Plug.Router

    plug :match
    plug :dispatch

    forward "/:key/mcp", to: Phantom.Plug, init_opts: [router: Phantom.PlugRejectedTest.Gate]
  end

  defmodule Forwarded do
    use Plug.Router

    @gate [router: Phantom.PlugRejectedTest.Gate]

    plug :match
    plug :dispatch

    forward "/mcp", to: Phantom.Plug, init_opts: @gate
    forward "/keys/:key/mcp", to: Phantom.Plug, init_opts: @gate
    forward "/ignored/:_key/mcp", to: Phantom.Plug, init_opts: @gate
    forward "/part/key-:key/mcp", to: Phantom.Plug, init_opts: @gate
    forward "/nested/:key", to: Phantom.PlugRejectedTest.Nested
  end

  defmodule Phoenix do
    use Elixir.Phoenix.Router

    scope "/api" do
      forward "/mcp", Phantom.Plug, router: Phantom.PlugRejectedTest.Gate
      forward "/plug", Phantom.PlugRejectedTest.Forwarded
    end
  end

  @event [:phantom, :plug, :request, :rejected]
  @allowed "http://localhost:4000"

  setup do
    ref = :telemetry_test.attach_event_handlers(self(), [@event])
    on_exit(fn -> :telemetry.detach(ref) end)
    %{ref: ref}
  end

  defp ping(path \\ "/mcp", headers) do
    conn = conn(:post, path, %{jsonrpc: "2.0", id: 1, method: "ping"})

    Enum.reduce([{"content-type", "application/json"} | headers], conn, fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
  end

  defp answer(conn, opts \\ []),
    do: Phantom.Plug.call(conn, Phantom.Plug.init([router: Gate] ++ opts)).status

  defp event(ref) do
    assert_received {@event, ^ref, measurements, meta}
    refute_received {@event, ^ref, _measurements, _meta}
    assert %{system_time: time} = measurements
    assert is_integer(time)
    meta
  end

  test "a refused origin is reported with its value", %{ref: ref} do
    assert answer(ping([{"origin", "https://evil.example"}])) == 403

    assert event(ref) == %{
             kind: :auth_failure,
             reason: :origin_not_allowed,
             status: 403,
             router: Gate,
             path: nil,
             origin: "https://evil.example"
           }
  end

  test "a preflight from a refused origin is too", %{ref: ref} do
    conn = :options |> conn("/mcp") |> put_req_header("origin", "https://evil.example")
    assert answer(conn) == 403
    assert %{reason: :origin_not_allowed, origin: "https://evil.example"} = event(ref)
  end

  test "the origin doesn't hold on to the request it was read from", %{ref: ref} do
    sent = "https://#{String.duplicate("evil", 30)}.example"
    origin = binary_part(String.duplicate("x", 1_000) <> sent, 1_000, byte_size(sent))
    assert :binary.referenced_byte_size(origin) > 1_000

    assert answer(ping([{"origin", origin}])) == 403
    assert %{origin: ^origin = copy} = event(ref)
    assert :binary.referenced_byte_size(copy) == byte_size(origin)
  end

  test "the other reasons are reported without the origin", %{ref: ref} do
    for {reason, status, headers, opts} <- [
          {:host_not_allowed, 403, [], [hosts: ["mcp.example"]]},
          {:request_too_large, 413, [{"content-length", "11"}], [max_request_size: 10]},
          {:unauthorized, 401, [{"x-answer", "unauthorized"}], []},
          {:forbidden, 403, [{"x-answer", "forbidden"}], []}
        ] do
      assert answer(ping([{"origin", @allowed} | headers]), opts) == status

      assert event(ref) == %{
               kind: :auth_failure,
               reason: reason,
               status: status,
               router: Gate,
               path: nil,
               origin: nil
             }
    end
  end

  test "a request that isn't turned away for who sent it isn't reported", %{ref: ref} do
    assert answer(ping([{"x-answer", "not_found"}])) == 404
    assert answer(ping([{"x-answer", "error"}])) == 400
    assert answer(ping([{"mcp-protocol-version", "1999-01-01"}])) == 400
    assert answer(conn(:put, "/mcp", %{})) == 405
    refute_received {@event, ^ref, _measurements, _meta}
    assert answer(:options |> conn("/mcp", %{}) |> put_req_header("origin", @allowed)) == 204
    refute_received {@event, ^ref, _measurements, _meta}
  end

  test "neither a token, another header nor the client's path or query is in it", %{ref: ref} do
    secrets = [
      {"authorization", "Bearer token_s3cret"},
      {"cookie", "session=cookie_s3cret"},
      {"x-api-key", "key_s3cret"},
      {"mcp-session-id", "session_s3cret"},
      {"referer", "https://app.example/?t=referer_s3cret"}
    ]

    for headers <- [
          [{"origin", "https://evil.example"}],
          [{"x-answer", "unauthorized"}],
          [{"x-answer", "forbidden"}]
        ] do
      conn = ping("/mcp/path_s3cret?token=query_s3cret", secrets ++ headers)
      assert Forwarded.call(conn, []).status in [401, 403]
      meta = event(ref)
      assert meta.path == "/mcp"
      refute inspect(meta, limit: :infinity, printable_limit: :infinity) =~ "s3cret"
    end
  end

  test "only the words of its routes are in the path it's mounted at", %{ref: ref} do
    for {router, path, shown} <- [
          {Forwarded, "/keys/key_s3cret/mcp", "/keys/…/mcp"},
          {Forwarded, "/keys/key%2F_s3cret/mcp/more_s3cret", "/keys/…/mcp"},
          {Forwarded, "/ignored/key_s3cret/mcp", "/ignored/…/mcp"},
          {Forwarded, "/part/key-s3cret/mcp", "/part/…/mcp"},
          {Forwarded, "/nested/outer_s3cret/inner_s3cret/mcp", "/nested/…/…/mcp"},
          {Phoenix, "/api/mcp/more_s3cret", "/api/mcp"},
          {Phoenix, "/api/plug/keys/key_s3cret/mcp", "/api/plug/keys/…/mcp"}
        ] do
      conn = path |> ping([{"x-answer", "unauthorized"}]) |> router.call(router.init([]))
      assert conn.status == 401
      assert event(ref).path == shown
    end
  end

  # Phoenix 1.6 has the script name and the forwards there, and 1.7 only the script name.
  test "it's refused all the same when Phoenix says otherwise where its router is",
       %{ref: ref} do
    for mounted <- [{[], %{}}, nil, :other] do
      conn =
        [{"origin", "https://evil.example"}]
        |> ping()
        |> put_private(:phoenix_router, Phoenix)
        |> put_private(Phoenix, mounted)

      assert answer(%{conn | script_name: ["api", "key_s3cret"], path_info: []}) == 403
      assert %{path: "/…/…", origin: "https://evil.example"} = event(ref)
    end
  end

  test "what's before the router that forwards isn't in it either", %{ref: ref} do
    for {router, path} <- [{Forwarded, "/mcp"}, {Phoenix, "/api/mcp"}] do
      conn = %{ping(path, [{"x-answer", "unauthorized"}]) | script_name: ["s3cret"]}
      router.call(conn, router.init([]))
      assert event(ref).path == "/…" <> path
    end
  end
end
