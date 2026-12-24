defmodule Phantom.Dashboard.SessionsTest do
  # Uses the application's own history and sessions, and starts nodes, which every node
  # picker lists.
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
  alias Phantom.DashboardTest.Sessions

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup do
    History.trim(0)
    Sessions.clear()

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
      Sessions.clear()
    end)
  end

  defp call(session_id, seconds_ago, attrs \\ []) do
    Map.merge(
      %{
        at: System.system_time(:microsecond) - seconds_ago * 1_000_000,
        method: "tools/call",
        name: "greet",
        outcome: :ok,
        session_id: session_id,
        client_name: "acme-support",
        client_version: "2.3.0",
        protocol_version: "2025-11-25"
      },
      Map.new(attrs)
    )
  end

  defp record(session_id, seconds_ago, attrs \\ []),
    do: :ok = session_id |> call(seconds_ago, attrs) |> History.record()

  defp open_stream(id, meta \\ %{}) do
    pid = Sessions.open_stream(id, meta)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp open(path \\ "/runtime/sessions") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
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

  defp rows(view), do: texts(view, "#sessions-live tbody tr")

  describe "the live sessions" do
    setup do: start_supervised!(Recorder) && :ok

    test "are under their node, the latest active first" do
      quiet = Sessions.start(Sessions.id(58 * 60 + 30, "5f7be004"))
      busy = Sessions.start(Sessions.id(2 * 3600 + 10 * 60 + 30, "a90c11e2"))
      open_stream(busy)
      record(quiet, 12 * 60 + 30)
      record(quiet, 50 * 60)
      record(busy, 90)

      view = open()
      assert has_element?(view, "#sessions header", "2 live sessions")
      assert has_element?(view, "#sessions header", "1 open stream")

      assert rows(view) == [
               "#{node()} 2 sessions, 1 open stream",
               "…a90c11e2 acme-support 2.3.0 2 h 10 min 1 min ago Open 1",
               "…5f7be004 acme-support 2.3.0 58 min 12 min ago None 2"
             ]
    end

    test "never show a whole ID, which lets someone act as that client" do
      id = Sessions.start(Sessions.id(60, "a90c11e2"))
      short = Sessions.start("short-id")
      record(id, 1)
      record(short, 1)

      html = render(open())
      assert html =~ "…a90c11e2"
      refute html =~ id
      refute html =~ short
    end

    test "show nothing of an ID that ends in bytes that aren't text, which no browser could be sent" do
      "made by the client" |> Kernel.<>(<<0xFF>>) |> Sessions.start() |> record(1)
      html = render(open())

      assert String.valid?(html)
      refute html =~ "client" <> <<0xFF>>
      assert html =~ "<code>…</code>"
    end

    test "are those that Phantom still knows, not every one that called" do
      ended = Sessions.start(Sessions.id(60, "00000001"))
      record(ended, 1)
      assert [_node, "…00000001 " <> _] = rows(open())

      Phantom.SessionMeta.delete(ended)
      view = open()
      assert rows(view) == []
      assert has_element?(view, "#sessions", "No live sessions on #{node()}.")
    end

    test "leave out a client that keeps none, though it has a stream or calls" do
      id = Sessions.id(60, "00000001")
      open_stream(id, %{"name" => "acme-support"})
      record(id, 1, protocol_version: "2026-07-28")
      assert rows(open()) == []
    end

    test "count only calls" do
      id = Sessions.start(Sessions.id(600, "00000001"))
      record(id, 300)
      record(id, 1, method: "notifications/tasks", name: nil)
      assert [_node, "…00000001 acme-support 2.3.0 10 min 5 min ago None 1"] = rows(open())
    end

    test "aren't kept longer by the page" do
      id = Sessions.start(Sessions.id(60, "00000001"))
      record(id, 1)
      before = :ets.lookup(Phantom.SessionMeta, id)
      open()
      assert :ets.lookup(Phantom.SessionMeta, id) == before
    end

    test "show what a client says of itself, whatever that is" do
      for {ending, client} <- [
            {"00000001", nil},
            {"00000002", %{"name" => %{"not" => "text"}}},
            {"00000003", "not a map"},
            {"00000004", %{"name" => "just-a-name", "version" => ["1"]}},
            {"00000005", %{"name" => String.duplicate("é", 5_000)}},
            {"00000006", %{"name" => " ", "version" => "1.0"}}
          ],
          do: ending |> then(&Sessions.id(60, &1)) |> Sessions.start(client) |> record(1)

      view = open()
      clients = Map.new(rows(view), &{&1 |> String.split() |> hd(), &1})
      assert clients["…00000001"] =~ "Gave no name"
      assert clients["…00000002"] =~ "Gave no name"
      assert clients["…00000003"] =~ "Gave no name"
      assert clients["…00000004"] =~ " just-a-name 1 min"
      assert clients["…00000006"] =~ "Gave no name 1 min"
      assert clients["…00000005"] =~ ~r/ é+… 1 min/u
      refute render(view) =~ String.duplicate("é", 101)
    end

    test "have no age when their ID isn't one that Phantom made" do
      "a-client-made-this-one" |> Sessions.start() |> record(1)
      assert [_node, "…this-one acme-support 2.3.0 – 1 s ago None 1"] = rows(open())
    end

    test "have no age when their ID only looks like one that Phantom made" do
      for id <- ~w[-fffffff-ffff-7000-8000-000000000001 019b4c1e-7a10-7000-8000-not-hex00002] do
        id |> Sessions.start() |> record(1)
      end

      assert [_node, one, other] = view = rows(open())
      assert Enum.all?([one, other], &(&1 =~ "acme-support 2.3.0 – 1 s ago")), inspect(view)
    end

    test "are in the order of their IDs when nothing else tells them apart" do
      endings = for n <- 10..40, do: "000000#{n}"

      endings
      |> Enum.shuffle()
      |> Enum.each(&Sessions.start("019b4c1e-7a10-7000-8000-0000" <> &1))

      [_no_node | rows] = rows(open("/runtime/sessions?node=all"))
      assert Enum.map(rows, &(&1 |> String.split() |> hd())) == Enum.map(endings, &"…#{&1}")
    end

    test "are shown 100 at a time, and every one can be reached" do
      ids = for n <- 1..101, do: Sessions.start(Sessions.id(600, "#{10_000_000 + n}"))
      for {id, n} <- Enum.with_index(ids, 1), do: record(id, n)

      view = open()
      assert [node | first] = rows(view)
      assert node =~ "101 sessions, 0 open streams"
      assert length(first) == 100
      assert has_element?(view, "#sessions-rows", "Showing 1–100 of 101 sessions")
      assert has_element?(view, "#sessions-rows button[disabled]", "Previous")

      click(view, "#sessions-rows button", "Next")
      assert [^node, "…10000101 " <> _] = rows(view)
      assert has_element?(view, "#sessions-rows button[disabled]", "Next")

      click(view, "#sessions header button", "Refresh")
      assert has_element?(view, "#sessions-rows", "Showing 101–101 of 101 sessions")

      # With fewer sessions than before, there's no such page to stay on.
      ids |> Enum.take(1) |> Enum.each(&Phantom.SessionMeta.delete/1)
      click(view, "#sessions header button", "Refresh")
      assert length(rows(view)) == 101
      refute has_element?(view, "#sessions-rows")
    end

    @tag :capture_log
    test "stay on the page shown when reading another fails" do
      for n <- 1..101,
          do: "#{10_000_000 + n}" |> then(&Sessions.id(600, &1)) |> Sessions.start() |> record(n)

      {:ok, view, _html} =
        live_isolated(build_conn(), PageLive,
          session: %{"page" => Phantom.Dashboard.Sessions, "runtime_opts" => []}
        )

      render_async(view, @timeout)
      send(view.pid, {:runtime_opts, timeout: :never})
      click(view, "#page-rows button", "Next")
      assert has_element?(view, "[role=alert]", "This is what was read before.")
      assert has_element?(view, "#page-rows", "Showing 1–100 of 101")

      send(view.pid, {:runtime_opts, []})
      click(view, "#page header button", "Refresh")
      assert has_element?(view, "#page-rows", "Showing 1–100 of 101")
    end
  end

  describe "a session without calls in the history" do
    test "says that its last was before the history starts, once that dropped some" do
      start_supervised!(Recorder)
      Sessions.start(Sessions.id(4 * 3600 + 5 * 60 + 30, "9dd0c7f3"))
      for _call <- 1..1_000, do: record(nil, 3600)

      assert [
               "No node 1 session. It has no stream, and the history has none of its calls",
               "…9dd0c7f3 acme-support 2.3.0 4 h 5 min before " <> rest
             ] = rows(open("/runtime/sessions?node=all"))

      assert rest =~ ~r/\d\d:\d\d:\d\d UTC None 0$/
    end

    test "says that it made none when the history would have them" do
      start_supervised!(Recorder)
      # After recording started, by the clock of its ID.
      Sessions.start(Sessions.id(-1, "9dd0c7f3"))
      assert [_no_node, row] = rows(open("/runtime/sessions?node=all"))
      assert row == "…9dd0c7f3 acme-support 2.3.0 0 s No calls yet None 0"
    end

    test "claims neither when a node didn't answer" do
      start_supervised!(Recorder)
      Sessions.start(Sessions.id(60, "9dd0c7f3"))
      {os_pid, stuck} = Peer.start_stuck(:dashboard_sessions_stuck)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)
      view = open("/hurried/sessions?node=all")
      assert has_element?(view, "#sessions [role=alert]", "Partial: #{stuck} timed out after 1 s")

      assert rows(view) == [
               "No node 1 session. It has no stream, and the nodes that answered have none of its calls",
               "…9dd0c7f3 acme-support 2.3.0 1 min – None 0"
             ]
    end

    test "counts those that no node has" do
      start_supervised!(Recorder)
      for n <- 1..2, do: Sessions.start(Sessions.id(60, "0000000#{n}"))

      assert [
               "No node 2 sessions. They have no stream, and the history has none of their calls"
               | _
             ] = rows(open("/runtime/sessions?node=all"))
    end
  end

  describe "without sessions" do
    test "says that recording is off, and how to turn it on" do
      Sessions.start(Sessions.id(60, "00000001"))
      view = open()
      assert has_element?(view, "#sessions", "Phantom isn't recording calls.")
      assert has_element?(view, "#sessions details", "config :phantom_mcp_dashboard, :history")
      refute has_element?(view, "#sessions table")
    end

    test "says so, and where the clients are that don't keep one" do
      start_supervised!(Recorder)
      view = open("/runtime/sessions?node=all")
      assert has_element?(view, "#sessions", "No live sessions.")
      assert has_element?(view, "#sessions", "Clients on protocol 2026-07-28 don't keep a")
      assert has_element?(view, "#sessions p a[href='/runtime/clients?node=all']", "Clients")
      refute has_element?(view, "#sessions table")
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_sessions)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    defp start_dashboard(node) do
      {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      :ok
    end

    test "a session is under the one with its stream, or that took its last call", %{other: other} do
      start_supervised!(Recorder)
      start_dashboard(other)
      streaming = Sessions.id(600, "00000001")
      called = Sessions.id(600, "00000002")
      here = Sessions.id(600, "00000003")

      for id <- [streaming, called, here] do
        Sessions.start(id)
        :erpc.call(other, Sessions, :start, [id])
      end

      :erpc.call(other, Sessions, :open_stream, [streaming])
      record(streaming, 90)
      record(called, 200)
      :ok = :erpc.call(other, History, :record, [call(called, 150)])
      record(here, 90)

      view = open("/runtime/sessions?node=all")
      assert has_element?(view, "#sessions header", "3 live sessions")
      assert length(texts(view, "#sessions-history li")) == 2

      assert rows(view) == [
               "#{node()} 1 session, 0 open streams",
               "…00000003 acme-support 2.3.0 10 min 1 min ago None 1",
               "#{other} 2 sessions, 1 open stream",
               "…00000001 acme-support 2.3.0 10 min 1 min ago Open 1",
               "…00000002 acme-support 2.3.0 10 min 2 min ago None 2"
             ]

      assert hd(rows(open("/runtime/sessions?node=#{other}"))) ==
               "#{other} 2 sessions, 1 open stream"
    end

    test "names one that doesn't answer, beside what the others know", %{other: other} do
      start_supervised!(Recorder)
      "00000001" |> then(&Sessions.id(60, &1)) |> Sessions.start() |> record(1)
      view = open("/runtime/sessions?node=all")
      assert has_element?(view, "#sessions [role=alert]", "Partial: #{other}: ")
      assert [_node, "…00000001 " <> _] = rows(view)

      Sessions.clear()
      view = open("/runtime/sessions?node=all")
      assert has_element?(view, "#sessions", "No live sessions on the nodes that answered.")

      view = open("/runtime/sessions?node=#{other}")
      assert has_element?(view, "#sessions [role=alert]", to_string(other))
      refute has_element?(view, "#sessions", "No live sessions")
      refute has_element?(view, "#sessions", "isn't recording")
    end
  end

  test "a field marked redact: true never appears" do
    Phantom.Cache.register(MCPRouter)
    start_supervised!(Recorder)
    id = Sessions.start(Sessions.id(60, "a90c11e2"))

    MCP.post("1", "tools/call", MCP.tool("secret", %{"token" => "s3cret"}), session_id: id)
    assert_receive {:conn, _conn}, @timeout
    :sys.get_state(Recorder)

    view = open()
    assert [_node, "…a90c11e2 acme-support 2.3.0 1 min " <> _] = rows(view)
    refute render(view) =~ "s3cret"
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#sessions [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/sessions") |> response(403)
  end
end
