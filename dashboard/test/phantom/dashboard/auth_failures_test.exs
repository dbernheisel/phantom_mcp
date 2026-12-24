defmodule Phantom.Dashboard.AuthFailuresTest do
  # Uses the application's own history, and starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCP
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @on [auth_failures: true]
  @event [:phantom, :plug, :request, :rejected]

  setup do
    History.trim(0)
    configure(@on)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)
  end

  defp configure(config), do: Application.put_env(:phantom_mcp_dashboard, :history, config)

  # Half a second past each time, so that a small difference doesn't show another one.
  defp ago(seconds), do: System.system_time(:microsecond) - seconds * 1_000_000 - 500_000

  defp rejection(reason, status, seconds_ago, attrs \\ []) do
    Map.merge(
      %{
        kind: :auth_failure,
        at: ago(seconds_ago),
        reason: reason,
        status: status,
        path: "/mcp",
        origin: nil
      },
      Map.new(attrs)
    )
  end

  defp record(rejection), do: :ok = History.record(rejection)

  defp open(path \\ "/runtime/auth-failures") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp texts(view, selector) do
    for node <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        do: node |> LazyHTML.to_tree() |> words() |> Enum.join(" ")
  end

  # Each element's text apart, as LazyHTML.text/1 runs a row's cells together.
  defp words({_tag, _attributes, children}), do: words(children)
  defp words(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &words/1)
  defp words({:comment, _comment}), do: []
  defp words(text), do: String.split(text)

  defp reasons(view), do: texts(view, "#auth-failures-reasons tbody tr")

  # Without when each was turned away.
  defp recent(view) do
    for row <- texts(view, "#auth-failures-recent tbody tr"),
        do: String.replace(row, ~r/^(\d{4}-\d\d-\d\d )?\d\d:\d\d:\d\d /, "")
  end

  describe "the reasons" do
    test "are counted, the most first, with the answer, the last and who decided" do
      for n <- 1..3, do: record(rejection(:origin_not_allowed, 403, 118 + n, origin: "a"))
      for n <- 1..2, do: record(rejection(:unauthorized, 401, 358 + n))
      record(rejection(:request_too_large, 413, 3_605))
      record(rejection(:forbidden, 403, 1_985))
      record(rejection(:rate_limited, 429, 1_085))
      record(rejection(:host_not_allowed, 403, 65))
      record(rejection(:banned, nil, 5))

      view = open()
      assert has_element?(view, "#auth-failures header", "10 requests turned away")

      assert reasons(view) == [
               "Origin not allowed 403 3 1 min ago Phantom",
               "Not signed in, or token refused 401 2 5 min ago Your router's connect/2",
               "banned – 1 5 s ago Your application",
               "Host not allowed 403 1 1 min ago Phantom",
               "Too many requests 429 1 18 min ago Your rate limiter",
               "Forbidden 403 1 33 min ago Your router's connect/2",
               "Request too large 413 1 1 h ago Phantom"
             ]
    end

    test "are apart when they're answered differently" do
      record(rejection(:rate_limited, 429, 10))
      record(rejection(:rate_limited, 503, 20))

      assert reasons(open()) == [
               "Too many requests 429 1 10 s ago Your rate limiter",
               "Too many requests 503 1 20 s ago Your rate limiter"
             ]
    end
  end

  describe "the recent requests" do
    test "have the reason, the path, a refused origin and the node, the latest first" do
      record(rejection(:unauthorized, 401, 30))
      record(rejection(:origin_not_allowed, 403, 20, origin: "https://evil.example"))
      record(rejection(:rate_limited, 429, 10, path: nil))

      assert recent(open()) == [
               "Too many requests – – #{node()}",
               "Origin not allowed /mcp https://evil.example #{node()}",
               "Not signed in, or token refused /mcp – #{node()}"
             ]
    end

    test "are shown a few at a time" do
      for n <- 1..11, do: record(rejection(:unauthorized, 401, n))
      view = open()
      assert length(recent(view)) == 10
      assert has_element?(view, "#auth-failures-more-recent", "Showing 10 of 11.")

      view |> element("#auth-failures-more-recent button", "Show more") |> render_click()
      assert length(recent(view)) == 11
      refute has_element?(view, "#auth-failures-more-recent")
    end

    test "show markup in an origin as text" do
      origin = "https://<script>alert(1)</script><img src=x onerror=alert(2)>.example"
      record(rejection(:origin_not_allowed, 403, 10, origin: origin))

      view = open()
      assert recent(view) |> hd() =~ "<script>alert(1)</script><img src=x onerror=alert(2)>"
      refute has_element?(view, "#auth-failures script")
      refute has_element?(view, "#auth-failures img")
      assert render(view) =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    end

    test "cut a long origin short, and show one that isn't text" do
      record(rejection(:origin_not_allowed, 403, 20, origin: String.duplicate("o", 9_000)))
      record(rejection(:origin_not_allowed, 403, 10, origin: "https://" <> <<0xFF, 0xC3>>))

      assert ["Origin not allowed /mcp https://" <> _, "Origin not allowed /mcp ooo" <> long] =
               recent(open())

      assert byte_size(long) < 300
    end
  end

  test "shows one that an application recorded with no more than its time and reason" do
    record(%{kind: :auth_failure, at: ago(10), reason: :banned})
    view = open()
    assert reasons(view) == ["banned – 1 10 s ago Your application"]
    assert recent(view) == ["banned – – #{node()}"]
  end

  describe "until the application turns it on" do
    test "it's dimmed in the sidebar, which says that it's off" do
      for config <- [[], [capture: true], [auth_failures: false]] do
        configure(config)
        view = open("/runtime/calls")

        assert has_element?(
                 view,
                 "nav button[popovertarget=unavailable-auth-failures]",
                 "Auth failures"
               )

        refute has_element?(view, "nav a", "Auth failures")
        assert has_element?(view, "#page-picker option[value=auth-failures][disabled]")
        assert has_element?(view, "#unavailable-auth-failures b", "Auth failures is off")
        refute has_element?(view, "#unavailable-auth-failures", "isn't available")
        assert has_element?(view, "#unavailable-auth-failures", "It shows who was turned away")
      end

      configure(@on)
      view = open("/runtime/calls")
      assert has_element?(view, "nav a", "Auth failures")
      refute has_element?(view, "#unavailable-auth-failures")
    end

    test "it's between A2A and the pages about the node" do
      titles = open() |> texts("nav section:nth-of-type(2) li")
      assert List.last(titles) == "Auth failures"
      assert "A2A" == Enum.at(titles, -2)
    end

    test "its address shows how to turn it on, and nothing that was recorded before" do
      record(rejection(:origin_not_allowed, 403, 10, origin: "https://evil.example"))
      configure([])

      for path <- ["/runtime/auth-failures", "/runtime/auth-failures?node=all"] do
        view = open(path)
        assert has_element?(view, "#auth-failures", "Auth failures is off")
        assert has_element?(view, "#auth-failures details", "auth_failures: true")
        refute has_element?(view, "#auth-failures table")
        refute render(view) =~ "evil.example"
      end
    end
  end

  describe "without any" do
    test "says that they aren't recorded, and how to turn it on" do
      view = open()
      assert has_element?(view, "#auth-failures", "isn't recording the requests it turns away")
      assert has_element?(view, "#auth-failures details", "capture: true, auth_failures: true")
      refute has_element?(view, "#auth-failures table")
    end

    test "says since when there were none" do
      start_supervised!(Recorder)
      # A call isn't one, and doesn't say how far back these go.
      :ok = History.record(%{at: ago(60), method: "tools/call", name: "echo", outcome: :ok})
      view = open()
      assert [text] = texts(view, "#auth-failures-none")
      assert text =~ ~r/^No request was turned away since \d\d:\d\d:\d\d UTC on #{node()}\.$/
      refute has_element?(view, "#auth-failures table")
    end

    test "still shows what was recorded before recording was turned off" do
      record(rejection(:unauthorized, 401, 10))
      view = open()
      assert [_reason] = reasons(view)
      assert has_element?(view, "#auth-failures-history", "isn't recorded now")
    end
  end

  test "says how far back a full history of them goes" do
    configure(@on ++ [max_entries: 2])
    start_supervised!(Recorder)
    for n <- [9, 8], do: record(rejection(:unauthorized, 401, n))
    assert has_element?(open(), "#auth-failures-history", "It's full, so each new entry drops")
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_auth_failures)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    defp start_on(other, config) do
      :ok = :erpc.call(other, Application, :put_env, [:phantom_mcp_dashboard, :history, config])
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
    end

    test "adds up what each has", %{other: other} do
      start_on(other, @on)
      record(rejection(:unauthorized, 401, 30))
      there = rejection(:unauthorized, 401, 20)
      :ok = :erpc.call(other, History, :record, [there])

      assert reasons(open()) == [
               "Not signed in, or token refused 401 1 30 s ago Your router's connect/2"
             ]

      view = open("/runtime/auth-failures?node=all")

      assert reasons(view) == [
               "Not signed in, or token refused 401 2 20 s ago Your router's connect/2"
             ]

      assert recent(view) == [
               "Not signed in, or token refused /mcp – #{other}",
               "Not signed in, or token refused /mcp – #{node()}"
             ]
    end

    test "shows none of a node where it's off", %{other: other} do
      start_on(other, [])
      start_supervised!(Recorder)
      there = rejection(:origin_not_allowed, 403, 20, origin: "https://evil.example")
      :ok = :erpc.call(other, History, :record, [there])

      view = open("/runtime/auth-failures?node=all")
      refute render(view) =~ "evil.example"
      assert [none] = texts(view, "#auth-failures-none")
      assert none == "No request was turned away on the nodes that record it."

      assert has_element?(
               view,
               "#auth-failures-history li",
               "History on #{other} isn't recorded."
             )
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      # Without the application, it has no history to read.
      :ok = :erpc.call(other, Application, :put_env, [:phantom_mcp_dashboard, :history, @on])
      start_supervised!(Recorder)
      view = open("/runtime/auth-failures?node=all")
      assert has_element?(view, "#auth-failures [role=alert]", "Partial: #{other}: ")
      assert [none] = texts(view, "#auth-failures-none")
      assert none =~ ~r/since \S+ UTC on the nodes that answered\.$/

      record(rejection(:unauthorized, 401, 10))
      assert [_reason] = reasons(open("/runtime/auth-failures?node=all"))

      view = open("/runtime/auth-failures?node=#{other}")
      assert has_element?(view, "#auth-failures [role=alert]", to_string(other))
      refute has_element?(view, "#auth-failures-none")
      refute has_element?(view, "#auth-failures", "isn't recording")
    end
  end

  describe "from real requests" do
    setup do
      start_supervised!(Recorder)
      :ok
    end

    defp turn_away(headers, opts \\ []) do
      conn = Plug.Test.conn(:post, "/path_s3cret?token=query_s3cret", %{"method" => "ping"})

      Enum.reduce(headers, %{conn | script_name: ["mcp"]}, fn {name, value}, conn ->
        Plug.Conn.put_req_header(conn, name, value)
      end)
      |> Phantom.Plug.call(Phantom.Plug.init([router: MCPRouter] ++ opts))
    end

    test "the refused origin is in the event, the entry and the page, and no token or header is" do
      ref = :telemetry_test.attach_event_handlers(self(), [@event])
      on_exit(fn -> :telemetry.detach(ref) end)

      secrets = [
        {"authorization", "Bearer token_s3cret"},
        {"cookie", "session=cookie_s3cret"},
        {"x-api-key", "key_s3cret"},
        {"mcp-session-id", "session_s3cret"}
      ]

      turn_away([{"origin", "https://evil.example"} | secrets])
      turn_away([{"origin", "https://browser_s3cret.example"} | secrets], hosts: ["mcp.example"])
      :sys.get_state(Recorder)

      assert_received {@event, ^ref, _, %{origin: "https://evil.example"} = refused_origin}
      assert_received {@event, ^ref, _, %{origin: nil} = refused_host}

      assert [%{origin: nil}, %{origin: "https://evil.example"}] =
               rejections = History.list(kind: :auth_failure)

      view = open()

      assert recent(view) ==
               [
                 "Host not allowed /… – #{node()}",
                 "Origin not allowed /… https://evil.example #{node()}"
               ]

      for shown <- [refused_origin, refused_host, rejections],
          do: refute(inspect(shown, limit: :infinity, printable_limit: :infinity) =~ "s3cret")

      refute render(view) =~ "s3cret"
    end

    test "a field marked as redacted never appears" do
      Phantom.Cache.register(MCPRouter)
      MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "field_s3cret"}))
      assert_receive {:conn, _conn}, @timeout
      turn_away([{"origin", "https://evil.example"}])
      :sys.get_state(Recorder)

      view = open()
      assert [_rejection] = recent(view)
      refute render(view) =~ "s3cret"
    end
  end

  test "works alone in the host's own LiveView" do
    record(rejection(:unauthorized, 401, 10))

    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive, session: %{"page" => Phantom.Dashboard.AuthFailures})

    render_async(view, @timeout)
    refute has_element?(view, "nav")
    assert [_reason] = texts(view, "#page-reasons tbody tr")

    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    assert has_element?(view, "#page-nodes option[selected][value=all]")
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    configure(@on ++ [store: BrokenStore])
    view = open()
    assert has_element?(view, "#auth-failures [role=alert]", "its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/auth-failures") |> response(403)
  end
end
