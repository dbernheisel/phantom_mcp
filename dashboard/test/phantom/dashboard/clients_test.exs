defmodule Phantom.Dashboard.ClientsTest do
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

  defp call(attrs) do
    {seconds_ago, attrs} = attrs |> Map.new() |> Map.pop(:seconds_ago, 90)

    Map.merge(
      %{
        at: System.system_time(:microsecond) - seconds_ago * 1_000_000,
        method: "tools/call",
        name: "greet",
        outcome: :ok,
        session_id: "a session that ended",
        client_name: "claude-ai",
        client_version: "0.1.0",
        protocol_version: "2025-11-25"
      },
      attrs
    )
  end

  defp record(attrs), do: :ok = attrs |> call() |> History.record()

  defp open(path \\ "/runtime/clients") do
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

  defp rows(view), do: texts(view, "#clients-by-name tbody tr")

  describe "the clients" do
    test "are one row per name, version and protocol, the ones that call most first" do
      for _call <- 1..3, do: record(client_name: "acme-support", client_version: "2.3.0")
      record(client_name: "acme-support", client_version: "2.4.1", outcome: :tool_error)

      for _call <- 1..4,
          do:
            record(
              client_name: "acme-support",
              client_version: "2.4.1",
              protocol_version: "2026-07-28",
              seconds_ago: 5
            )

      record(outcome: :exception, seconds_ago: 3 * 3600 + 60)
      record(seconds_ago: 150)
      record(client_name: nil, client_version: nil, protocol_version: "2025-03-26")

      view = open()
      assert has_element?(view, "#clients header", "5 clients")

      assert rows(view) == [
               "acme-support 2.4.1 2026-07-28 Keeps none 4 0% 5 s ago",
               "acme-support 2.3.0 2025-11-25 0 3 0% 1 min ago",
               "claude-ai 0.1.0 2025-11-25 0 2 50% 2 min ago",
               "acme-support 2.4.1 2025-11-25 0 1 100% 1 min ago",
               "Gave no name – 2025-03-26 0 1 0% 1 min ago"
             ]
    end

    test "have their live sessions, also before the first call" do
      client = %{"name" => "claude-ai", "version" => "0.1.0"}
      for n <- 1..2, do: Sessions.start(Sessions.id(60, "0000000#{n}"), client)
      Sessions.start(Sessions.id(60, "00000003"), %{"name" => "idle", "version" => %{}})
      record([])

      assert rows(open("/runtime/clients?node=all")) == [
               "claude-ai 0.1.0 2025-11-25 2 1 0% 1 min ago",
               "idle – 2025-11-25 1 0 – –"
             ]
    end

    test "have only the live sessions of the node picked" do
      id = Sessions.id(60, "00000001")
      Sessions.start(id, %{"name" => "claude-ai", "version" => "0.1.0"})
      Sessions.start(Sessions.id(60, "00000002"), %{"name" => "claude-ai", "version" => "0.1.0"})
      record(session_id: id)
      assert ["claude-ai 0.1.0 2025-11-25 1 1 0% 1 min ago"] = rows(open())
    end

    test "aren't given longer sessions by the page" do
      id = Sessions.start(Sessions.id(60, "00000001"))
      before = :ets.lookup(Phantom.SessionMeta, id)
      open("/runtime/clients?node=all")
      assert :ets.lookup(Phantom.SessionMeta, id) == before
    end

    test "are what a live session's client says of itself, whatever that is" do
      for {ending, client} <- [
            {"00000001", nil},
            {"00000002", %{"name" => %{"not" => "text"}}},
            {"00000003", "not a map"},
            {"00000004", %{"name" => " ", "version" => "1.0"}},
            {"00000005", %{"name" => "just-a-name", "version" => ["1"]}}
          ],
          do: ending |> then(&Sessions.id(60, &1)) |> Sessions.start(client)

      record([])

      assert rows(open("/runtime/clients?node=all")) == [
               "claude-ai 0.1.0 2025-11-25 0 1 0% 1 min ago",
               "Gave no name – 2025-11-25 4 0 – –",
               "just-a-name – 2025-11-25 1 0 – –"
             ]
    end

    test "leave a call that asked a question out of how many failed" do
      record(outcome: :input_required)
      assert ["claude-ai 0.1.0 2025-11-25 0 1 – 1 min ago"] = rows(open())
      record(outcome: :jsonrpc_error)
      record(outcome: :cancelled)
      assert ["claude-ai 0.1.0 2025-11-25 0 3 50% 1 min ago"] = rows(open())
    end

    test "leave out what isn't a call" do
      record([])
      record(method: "a2a/push", name: "example.com", client_name: nil)
      assert ["claude-ai " <> _] = rows(open())
    end

    test "are apart when only the ends of their long names differ" do
      long = String.duplicate("é", 5_000)
      for ending <- ["one", "two"], do: record(client_name: long <> ending)
      view = open()
      assert length(rows(view)) == 2
      refute render(view) =~ String.duplicate("é", 101)
    end

    test "are nameless when their name is blank, whatever their version" do
      record(client_name: nil, client_version: nil)
      record(client_name: "", client_version: "")
      record(client_name: " \n", client_version: "1.0")
      record(client_version: " ")

      assert rows(open()) == [
               "Gave no name – 2025-11-25 0 3 0% 1 min ago",
               "claude-ai – 2025-11-25 0 1 0% 1 min ago"
             ]
    end

    test "are one row for every protocol version that Phantom doesn't have, as a request can name any" do
      for n <- 1..3, do: record(protocol_version: "#{n}" <> String.duplicate("x", 100_000))
      view = open()

      assert rows(view) == ["claude-ai 0.1.0 – 0 3 0% 1 min ago"]
      assert texts(view, "#clients-protocols li") == ["Not known 3"]
      refute render(view) =~ "xxx"
    end

    test "are shown 100 at a time, and every one can be reached" do
      for n <- 1..101, do: record(client_name: "client #{n}")
      view = open()
      first = rows(view)
      assert length(first) == 100
      assert has_element?(view, "#clients-rows", "Showing 1–100 of 101 clients")
      click(view, "#clients-rows button", "Next")
      assert [last] = rows(view)
      refute last in first
      assert has_element?(view, "#clients-rows button[disabled]", "Next")
    end
  end

  test "calls are added up by protocol version" do
    for _call <- 1..3, do: record([])
    record(protocol_version: "2026-07-28")
    record(protocol_version: nil)

    view = open()

    assert texts(view, "#clients-protocols li") == [
             "2025-11-25 3",
             "2026-07-28 1",
             "Not known 1"
           ]

    assert has_element?(view, "#clients-protocols li:first-child rect[width='60.0%']")
  end

  describe "without clients" do
    test "says that recording is off, and how to turn it on" do
      view = open()
      assert has_element?(view, "#clients", "Phantom isn't recording calls.")
      assert has_element?(view, "#clients details", "config :phantom_mcp_dashboard, :history")
      refute has_element?(view, "#clients table")
    end

    test "says since when none has called" do
      start_supervised!(Recorder)
      view = open()
      assert has_element?(view, "#clients", ~r/No client has called since \d\d:\d\d:\d\d UTC\./)
      refute has_element?(view, "#clients table")
      refute has_element?(view, "#clients-protocols")
    end

    test "says since when the history goes back once it's full of other entries" do
      start_supervised!(Recorder)
      now = DateTime.utc_now()

      # The history drops the oldest first, so it goes back to after recording started.
      at = DateTime.to_unix(now, :microsecond) + 60_000_000

      for n <- 0..999,
          do: :ok = History.record(%{at: at + n, method: "a2a/push", name: "example.com"})

      later = now |> DateTime.add(60) |> Calendar.strftime("%H:%M:%S")
      assert has_element?(open(), "#clients", "No client has called since")
      assert has_element?(open(), "#clients", "#{later} UTC")
    end

    test "says that they aren't in the history when it isn't recorded now" do
      :ok = History.record(%{at: 1, method: "a2a/push", name: "example.com"})
      assert has_element?(open(), "#clients", "No clients in the history.")
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_clients)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    test "adds up each node's calls", %{other: other} do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      for _call <- 1..3, do: record([])
      failed = call(outcome: :tool_error, seconds_ago: 5)
      :ok = :erpc.call(other, History, :record, [failed])

      view = open("/runtime/clients?node=all")
      assert ["claude-ai 0.1.0 2025-11-25 0 4 25% 5 s ago"] = rows(view)
      assert texts(view, "#clients-protocols li") == ["2025-11-25 4"]
      assert length(texts(view, "#clients-history li")) == 2
    end

    test "counts a live session on the one with its stream, or that took its last call",
         %{other: other} do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      client = %{"name" => "claude-ai", "version" => "0.1.0"}
      [streaming, called, here] = for n <- 1..3, do: Sessions.id(600, "0000000#{n}")

      for id <- [streaming, called, here] do
        Sessions.start(id, client)
        :erpc.call(other, Sessions, :start, [id, client])
      end

      :erpc.call(other, Sessions, :open_stream, [streaming])
      record(session_id: streaming)
      record(session_id: called, seconds_ago: 200)
      last = call(session_id: called, seconds_ago: 150)
      :ok = :erpc.call(other, History, :record, [last])
      record(session_id: here)

      assert ["claude-ai 0.1.0 2025-11-25 3 4 0% 1 min ago"] =
               rows(open("/runtime/clients?node=all"))

      assert ["claude-ai 0.1.0 2025-11-25 2 1 0% 2 min ago"] =
               rows(open("/runtime/clients?node=#{other}"))
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      record([])
      view = open("/runtime/clients?node=all")
      assert has_element?(view, "#clients [role=alert]", "Partial: #{other}: ")
      assert ["claude-ai " <> _] = rows(view)

      History.trim(0)
      start_supervised!(Recorder)
      view = open("/runtime/clients?node=all")
      assert has_element?(view, "#clients", "on the nodes that answered.")

      view = open("/runtime/clients?node=#{other}")
      assert has_element?(view, "#clients [role=alert]", to_string(other))
      refute has_element?(view, "#clients", "No client")
    end
  end

  test "a field marked redact: true never appears" do
    Phantom.Cache.register(MCPRouter)
    start_supervised!(Recorder)

    meta = %{"io.modelcontextprotocol/clientInfo" => %{"name" => "cursor", "version" => "1.0"}}
    MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "s3cret"}), meta: meta)
    assert_receive {:conn, _conn}, @timeout
    :sys.get_state(Recorder)

    view = open()
    assert ["cursor 1.0 2026-07-28 Keeps none 1 0% " <> _] = rows(view)
    refute render(view) =~ "s3cret"
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#clients [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/clients") |> response(403)
  end
end
