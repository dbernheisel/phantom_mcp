defmodule Phantom.Tools.RuntimePhoenixTest do
  use ExUnit.Case, async: true

  @secret_key_base String.duplicate("secret-key-base-", 4)
  @pubsub Phantom.Tools.RuntimePhoenixTest.PubSub
  @endpoint Phantom.Tools.RuntimePhoenixTest.Endpoint

  # How long a test waits for a reply; the tool keeps its own deadline.
  @wait to_timeout(second: 10)

  defmodule Router do
    use Phantom.Router, name: "RuntimePhoenix", vsn: "1.0"

    mount_runtime_tools only: [:runtime_phoenix]
  end

  defmodule NoStateRouter do
    use Phantom.Router, name: "RuntimePhoenixNoState", vsn: "1.0"

    mount_runtime_tools only: [:runtime_phoenix], max_assigns: 0
  end

  defmodule Mask do
    def mask(_topic), do: "masked"
  end

  defmodule MaskRouter do
    use Phantom.Router, name: "RuntimePhoenixMask", vsn: "1.0"

    mount_runtime_tools only: [:runtime_phoenix], mask_topic: &Mask.mask/1
  end

  # Reads more stuck LiveViews than there are schedulers to run them side by side.
  defmodule QuickRouter do
    use Phantom.Router, name: "RuntimePhoenixQuick", vsn: "1.0"

    mount_runtime_tools only: [:runtime_phoenix],
                        timeout: 2_000,
                        max_assigns: System.schedulers_online() * 2 + 1
  end

  defmodule CapRouter do
    use Phantom.Router, name: "RuntimePhoenixCap", vsn: "1.0"

    mount_runtime_tools only: [:runtime_phoenix], max_collect: 1
  end

  defmodule RoomChannel do
    use Phoenix.Channel, log_join: false

    def join("room:" <> _id, _payload, socket), do: {:ok, socket}
  end

  defmodule UserSocket do
    use Phoenix.Socket

    channel "room:*", RoomChannel

    def connect(_params, socket, _info), do: {:ok, socket}
    def id(_socket), do: nil
  end

  defmodule Noop do
    def init(opts), do: opts
    def call(conn, _opts), do: conn
  end

  defmodule PageLive do
    use Phoenix.LiveView

    def render(assigns), do: ~H""
  end

  defmodule HomeLive do
    use Phoenix.LiveView

    def render(assigns), do: ~H""
  end

  # Elixir itself warns that the route after the glob can't match.
  {_router, _warnings} =
    Code.with_diagnostics(fn ->
      defmodule WebRouter do
        use Phoenix.Router, helpers: false
        import Phoenix.LiveView.Router

        get "/users/:id", Noop, :show
        get "/users/new", Noop, :new
        post "/users/new", Noop, :create
        get "/users/:id/edit", Noop, :edit

        get "/files/*path", Noop, :show
        get "/files/:name/raw", Noop, :raw

        scope "/admin", host: "admin." do
          get "/reports", Noop, :reports
        end

        get "/admin/reports", Noop, :public_reports

        scope "/", host: "admin." do
          live "/dash", PageLive, :index
        end

        live "/dash", HomeLive, :index

        forward "/api", Noop, api_key: "forward-secret"
        get "/api/things", Noop, :index

        live "/pages/:id", PageLive, :show
        get "/pages/new", Noop, :new

        match :*, "/any", Noop, :any
        delete "/any", Noop, :delete
      end
    end)

  alias __MODULE__.WebRouter

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :phantom_mcp

    socket "/socket", UserSocket

    plug WebRouter
  end

  defmodule DefaultServerEndpoint do
    use Phoenix.Endpoint, otp_app: :phantom_mcp
  end

  defmodule UnixEndpoint do
    use Phoenix.Endpoint, otp_app: :phantom_mcp
  end

  # Stands in for a LiveView process: LiveView's process label and a
  # LiveView socket in its state, as `Phoenix.LiveView.Channel` keeps them.
  defmodule LiveViewProcess do
    use GenServer

    def start_link({view, assigns}), do: GenServer.start_link(__MODULE__, {view, assigns})

    @impl true
    def init({view, assigns}) do
      Process.put(:"$process_label", {Phoenix.LiveView, view, "lv:phx-#{inspect(self())}"})
      {:ok, %{socket: %Phoenix.LiveView.Socket{assigns: assigns}, components: {%{}, %{}, 1}}}
    end

    # Grows its assigns by `n` rows every 10 ms, `steps` times, so growth
    # spans the window without growing without bound.
    @impl true
    def handle_call({:grow, n, steps}, _from, state) do
      send(self(), {:grow, n, steps})
      {:reply, :ok, state}
    end

    @impl true
    def handle_info({:grow, _n, 0}, state), do: {:noreply, state}

    def handle_info({:grow, n, steps}, %{socket: socket} = state) do
      assigns = Map.update(socket.assigns, :rows, [], &(Enum.to_list(1..n) ++ &1))
      Process.send_after(self(), {:grow, n, steps - 1}, 10)
      {:noreply, %{state | socket: %{socket | assigns: assigns}}}
    end
  end

  import Phantom.Test
  import Phoenix.ChannelTest

  doctest Phantom.Tools.Runtime, only: [mask_topic: 1]

  setup_all do
    Application.put_env(:phantom_mcp, Endpoint,
      secret_key_base: @secret_key_base,
      live_view: [signing_salt: "live-view-salt"],
      pubsub_server: @pubsub,
      server: false,
      url: [host: "example.test"],
      http: [ip: {127, 0, 0, 1}, port: 4999],
      check_origin: false
    )

    Application.put_env(:phantom_mcp, UnixEndpoint,
      secret_key_base: @secret_key_base,
      server: false,
      http: [ip: {:local, "/tmp/phantom_test.sock"}, port: 0]
    )

    Application.put_env(:phantom_mcp, DefaultServerEndpoint, secret_key_base: @secret_key_base)

    start_supervised!({Phoenix.PubSub, name: @pubsub})
    start_supervised!(Endpoint)
    start_supervised!(UnixEndpoint)
    :ok
  end

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: NoStateRouter)
    Phantom.Test.start(router: QuickRouter)
    Phantom.Test.start(router: MaskRouter)
    Phantom.Test.start(router: CapRouter)

    {:ok,
     session: build_session(Router),
     no_state: build_session(NoStateRouter),
     quick: build_session(QuickRouter),
     mask: build_session(MaskRouter),
     cap: build_session(CapRouter)}
  end

  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  defp phoenix(session, args),
    do: session |> call_tool(:runtime_phoenix, args, timeout: @wait) |> structured()

  defp view(test), do: Module.concat(__MODULE__, "View#{:erlang.phash2(test)}")

  defp start_live_view(view, assigns) do
    start_supervised!({LiveViewProcess, {view, assigns}}, id: make_ref())
  end

  describe "declaration" do
    test "is read-only and needs show" do
      tool = Enum.find(Router.__phantom__(:info).tools, &(&1.name == "runtime_phoenix"))

      assert tool.annotations.read_only_hint == true
      assert "show" in tool.input_schema.required
    end
  end

  describe "endpoints" do
    test "reports settings and sockets, never secrets", %{session: session} do
      result = call_tool(session, :runtime_phoenix, %{show: "endpoints"}, timeout: @wait)
      encoded = JSON.encode!(result)
      refute encoded =~ @secret_key_base
      refute encoded =~ "live-view-salt"

      assert %{rows: rows, errors: []} = structured(result)
      assert row = Enum.find(rows, &(&1.endpoint == inspect(Endpoint)))

      assert row.url == "http://example.test:4999"
      assert row.http == %{ip: "127.0.0.1", port: 4999}
      assert row.https == nil
      assert row.server == false
      assert row.check_origin == false
      assert row.pubsub_server == inspect(@pubsub)
      assert row.sockets == [%{path: "/socket", module: inspect(UserSocket)}]
      assert row.node == to_string(node())

      assert unix = Enum.find(rows, &(&1.endpoint == inspect(UnixEndpoint)))
      assert unix.http == %{ip: "local:/tmp/phantom_test.sock", port: 0}
    end

    test "an endpoint without its own server setting follows Phoenix's", %{session: session} do
      start_supervised!(DefaultServerEndpoint)
      name = inspect(DefaultServerEndpoint)

      assert %{rows: [%{server: false}]} = phoenix(session, %{show: "endpoints", name: name})

      serve_endpoints = Application.get_env(:phoenix, :serve_endpoints, false)
      on_exit(fn -> Application.put_env(:phoenix, :serve_endpoints, serve_endpoints) end)
      Application.put_env(:phoenix, :serve_endpoints, true)

      assert %{rows: [%{server: true}]} = phoenix(session, %{show: "endpoints", name: name})

      assert %{rows: [%{server: false}]} =
               phoenix(session, %{show: "endpoints", name: inspect(UnixEndpoint)})
    end
  end

  describe "unreachable_routes" do
    test "lists each route an earlier route always matches first", %{session: session} do
      assert %{rows: rows} =
               phoenix(session, %{show: "unreachable_routes", name: inspect(WebRouter)})

      found =
        Enum.map(rows, &{&1.verb, &1.path, &1.shadowed_by.verb, &1.shadowed_by.path})

      assert Enum.sort(found) ==
               Enum.sort([
                 {"GET", "/users/new", "GET", "/users/:id"},
                 {"GET", "/files/:name/raw", "GET", "/files/*path"},
                 {"GET", "/api/things", "*", "/api"},
                 {"DELETE", "/any", "*", "/any"},
                 {"GET", "/pages/new", "GET", "/pages/:id"}
               ])

      assert row = Enum.find(rows, &(&1.path == "/users/new"))
      assert row.router == inspect(WebRouter)
      assert row.plug == inspect(Noop)
      assert row.action == "new"

      assert forwarded = Enum.find(rows, &(&1.path == "/api/things"))
      assert forwarded.shadowed_by.action == nil
      refute JSON.encode!(rows) =~ "forward-secret"

      assert page = Enum.find(rows, &(&1.path == "/pages/new"))
      assert page.shadowed_by.plug == inspect(PageLive)
      assert page.shadowed_by.action == "show"
    end
  end

  describe "live_views" do
    test "groups by view and names the assigns that hold the largest", %{
      session: session,
      test: test
    } do
      view = view(test)
      secret = "s3cr3t-#{:erlang.phash2(test)}"
      start_live_view(view, %{rows: Enum.to_list(1..20_000), token: secret})
      start_live_view(view, %{rows: [], token: secret})

      result =
        call_tool(session, :runtime_phoenix, %{show: "live_views", name: inspect(view)},
          timeout: @wait
        )

      refute JSON.encode!(result) =~ secret

      assert %{rows: [row], errors: []} = structured(result)
      assert row.view == inspect(view)
      assert row.count == 2
      assert row.memory > 0
      assert row.largest.memory > 0
      assert [%{name: "rows", bytes: bytes} | _] = row.largest.assigns
      assert bytes > 20_000
      assert row.largest.assigns_bytes >= bytes
    end

    test "with window_ms, reports memory growth", %{no_state: no_state, test: test} do
      view = view(test)
      pid = start_live_view(view, %{rows: []})
      :ok = GenServer.call(pid, {:grow, 1_000, 500})

      assert %{rows: [row]} =
               phoenix(no_state, %{show: "live_views", name: inspect(view), window_ms: 500})

      assert row.memory_delta > 0
      assert row.largest.memory_delta > 0
    end

    test "with max_assigns 0, never reads state", %{no_state: no_state, test: test} do
      view = view(test)
      start_live_view(view, %{rows: [1, 2, 3]})

      assert %{rows: [row]} = phoenix(no_state, %{show: "live_views", name: inspect(view)})
      assert row.count == 1
      refute Map.has_key?(row.largest, :assigns)
    end

    test "LiveViews that don't answer are errors on their rows, within the deadline", %{
      quick: quick,
      test: test
    } do
      view = view(test)
      stuck = System.schedulers_online() * 2 + 1

      for i <- 1..stuck do
        pid =
          spawn_link(fn ->
            Process.put(:"$process_label", {Phoenix.LiveView, Module.concat(view, "S#{i}"), "lv"})
            receive do: (:never -> :ok)
          end)

        on_exit(fn -> Process.exit(pid, :kill) end)
      end

      assert %{rows: rows, errors: []} =
               phoenix(quick, %{show: "live_views", name: inspect(view), limit: stuck})

      assert length(rows) == stuck
      assert Enum.all?(rows, &(&1.largest.assigns_error =~ "timed out"))
    end
  end

  describe "channels" do
    test "groups channel processes by module", %{session: session} do
      {:ok, _, _} = UserSocket |> socket() |> subscribe_and_join(RoomChannel, "room:1")
      {:ok, _, _} = UserSocket |> socket() |> subscribe_and_join(RoomChannel, "room:2")

      assert %{rows: [row]} =
               phoenix(session, %{show: "channels", name: inspect(RoomChannel)})

      assert row.module == inspect(RoomChannel)
      assert row.count >= 2
      assert row.topics >= 2
      assert row.memory > 0
    end
  end

  describe "pubsub" do
    test "counts subscribers by topic, with IDs and tokens masked", %{session: session} do
      prefix = "phantom_test_sessions"
      token = Base.url_encode64(:crypto.strong_rand_bytes(32))
      uuid = "550e8400-e29b-41d4-a716-446655440000"

      subscribe_from_others(["#{prefix}:#{token}", "#{prefix}:#{token}", "#{prefix}:#{uuid}"])
      :ok = Phoenix.PubSub.subscribe(@pubsub, "#{prefix}:42")
      :ok = Phoenix.PubSub.subscribe(@pubsub, "#{prefix}:lobby")

      result =
        call_tool(session, :runtime_phoenix, %{show: "pubsub", name: prefix}, timeout: @wait)

      encoded = JSON.encode!(result)
      refute encoded =~ token
      refute encoded =~ uuid

      assert %{rows: [masked, lobby]} = structured(result)

      assert masked == %{
               node: to_string(node()),
               pubsub: inspect(@pubsub),
               topic: "#{prefix}:*",
               topics: 3,
               subscribers: 4,
               max_subscribers: 2
             }

      assert {lobby.topic, lobby.topics, lobby.subscribers} == {"#{prefix}:lobby", 1, 1}
    end

    test "masks with the :mask_topic function", %{mask: mask} do
      :ok = Phoenix.PubSub.subscribe(@pubsub, "phantom_test_custom:anything")

      assert %{rows: [%{topic: "masked"} | _]} =
               phoenix(mask, %{show: "pubsub", name: "masked"})
    end
  end

  describe "pubsub over max_collect" do
    test "counts nothing and says so", %{cap: cap} do
      subscribe_from_others(["phantom_test_cap:a", "phantom_test_cap:b"])

      assert %{rows: [], notes: notes} = phoenix(cap, %{show: "pubsub", name: "phantom_test_cap"})
      assert Enum.any?(notes, &(&1 =~ "#{inspect(@pubsub)} has" and &1 =~ "over max_collect"))
    end
  end

  describe "mask_topic/1" do
    test "keeps name-like parts and masks everything else" do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      for {topic, shown} <- [
            {"room:lobby", "room:lobby"},
            {"room:123", "room:*"},
            {"user:550E8400-E29B-41D4-A716-446655440000:notifications", "user:*:notifications"},
            {"users_sessions:#{token}", "users_sessions:*"},
            {"lv:phx-GDp9a9UZPiTxcgnE", "lv:*"},
            {"phoenix:live_reload", "phoenix:live_reload"},
            {"notifications_dashboard", "notifications_dashboard"},
            {token, "*"},
            {"user:alice@example.com", "user:*"},
            {"chat:Ab12", "chat:*"},
            {"room:room42", "room:*"},
            {String.duplicate("a", 33), "*"}
          ] do
        assert Phantom.Tools.Runtime.mask_topic(topic) == shown, topic
      end
    end
  end

  describe "bounds" do
    test "cuts rows to the limit and says so", %{session: session} do
      assert %{rows: [_], truncated: true, notes: notes} =
               phoenix(session, %{show: "unreachable_routes", name: inspect(WebRouter), limit: 1})

      assert Enum.any?(notes, &(&1 =~ "Showing 1 of 5"))
    end

    test "an unknown node is an error entry", %{session: session} do
      assert %{errors: [%{node: "nope@nowhere", error: "not connected"}]} =
               phoenix(session, %{show: "endpoints", nodes: ["nope@nowhere"]})
    end
  end

  defp subscribe_from_others(topics) do
    parent = self()

    for topic <- topics do
      pid =
        spawn_link(fn ->
          Phoenix.PubSub.subscribe(@pubsub, topic)
          send(parent, :subscribed)
          receive do: (:never -> :ok)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive :subscribed
    end
  end
end
