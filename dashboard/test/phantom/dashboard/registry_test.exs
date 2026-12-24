defmodule Phantom.Dashboard.RegistryTest do
  # Uses the application's own history and every router's list, and starts nodes, which
  # every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Cache
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCP
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.OrdersRouter
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup do
    History.trim(0)
    forget_routers()

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
      forget_routers()
    end)
  end

  # As on a node that has just started.
  defp forget_routers do
    for {key, _value} <- :persistent_term.get(),
        is_tuple(key) and tuple_size(key) in 3..4 and elem(key, 0) == Phantom,
        do: :persistent_term.erase(key)
  end

  defp record(attrs) do
    {seconds_ago, attrs} = attrs |> Map.new() |> Map.pop(:seconds_ago, 90)
    at = System.system_time(:microsecond) - seconds_ago * 1_000_000
    entry = %{at: at, method: "tools/call", name: "search_orders", outcome: :ok}
    :ok = entry |> Map.merge(attrs) |> History.record()
  end

  defp runtime_tool(name), do: %{name: name, handler: OrdersRouter, function: :search_orders}

  defp open(path \\ "/runtime/registry") do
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

  defp rows(view), do: texts(view, "#registry-items tbody tr")
  defp not_here(view), do: texts(view, "#registry-not-here tbody tr")
  defp tabs(view), do: texts(view, "#registry .tabs button")

  describe "the registry" do
    test "has every tool by name, with who added it, what it redacts, its calls and the last" do
      Cache.register(OrdersRouter)
      Cache.add_tool(OrdersRouter, runtime_tool("lookup_sku"))
      record(seconds_ago: 150)
      record(seconds_ago: 5, outcome: :tool_error)
      view = open()

      assert has_element?(view, "#registry .meta > span", inspect(OrdersRouter))
      assert tabs(view) == ["Tools 3", "Prompts 1", "Resources 1"]

      assert rows(view) == [
               "lookup_sku The running app – 0 Not in history",
               "refund_order The router approval_code, card.number, payers[].iban 0 Not in history",
               "search_orders The router – 2 5 s ago"
             ]

      refute has_element?(view, "#registry-not-here")
    end

    test "has the prompts and resources, each with its own calls" do
      Cache.register(OrdersRouter)
      # A tool's calls aren't a prompt's of the same name.
      record(name: "summarize")
      record(method: "prompts/get", name: "summarize", seconds_ago: 5)
      record(method: "resources/read", name: "orders://list/{id}")
      view = open()

      click(view, "#registry .tabs button", "Prompts")
      assert has_element?(view, "#registry .tabs button[aria-pressed=true]", "Prompts")
      assert rows(view) == ["summarize The router – 1 5 s ago"]

      click(view, "#registry .tabs button", "Resources")
      assert rows(view) == ["orders://list/{id} The router – 1 1 min ago"]
    end

    test "is what exists when it's read, as the running app adds and removes" do
      Cache.register(OrdersRouter)
      record([])
      view = open()
      assert length(rows(view)) == 2

      Cache.add_tool(OrdersRouter, runtime_tool("lookup_sku"))
      assert length(rows(view)) == 2
      click(view, "#registry header button", "Refresh")
      assert ["lookup_sku The running app" <> _, _, _] = rows(view)

      :persistent_term.put({Phantom, OrdersRouter, :tools}, [])
      click(view, "#registry header button", "Refresh")
      assert has_element?(view, "#registry", "This router has no tools.")

      assert not_here(view) == [
               "search_orders 1 1 min ago Removed, or a client has the name wrong"
             ]
    end

    test "has a group for each router" do
      Cache.register(OrdersRouter)
      Cache.register(MCPRouter)
      Cache.add_tool(MCPRouter, runtime_tool("search_orders"))
      record([])
      view = open()

      assert has_element?(view, "#registry header", "2 routers")

      assert [mcp, orders] = texts(view, "#registry-items tr.group")
      assert mcp =~ inspect(MCPRouter)
      assert orders =~ inspect(OrdersRouter)

      # The history doesn't have a call's router.
      assert ["search_orders The running app – 1" <> _, "search_orders The router – 1" <> _] =
               Enum.filter(rows(view), &(&1 =~ "search_orders"))

      assert has_element?(view, "#registry", "shows the calls of every router that has it")
      click(view, "#registry .tabs button", "Prompts")
      refute has_element?(view, "#registry", "shows the calls of every router that has it")
    end

    test "is shown 100 at a time, and every one can be reached" do
      Cache.register(OrdersRouter)

      Cache.add_tool(
        OrdersRouter,
        for(n <- 100..198, do: runtime_tool("a_tool_#{n}"))
      )

      view = open()
      assert length(rows(view)) == 100
      assert has_element?(view, "#registry-rows", "Showing 1–100 of 101 tools")
      click(view, "#registry-rows button", "Next")
      assert ["search_orders " <> _] = rows(view)

      click(view, "#registry .tabs button", "Prompts")
      assert ["summarize " <> _] = rows(view)
      click(view, "#registry .tabs button", "Tools")
      assert length(rows(view)) == 100
    end
  end

  test "starts another node, or all of them, at the first page" do
    Cache.register(OrdersRouter)
    Cache.add_tool(OrdersRouter, for(n <- 100..198, do: runtime_tool("a_tool_#{n}")))
    view = open()

    for node <- ["all", to_string(node())] do
      click(view, "#registry-rows button", "Next")
      assert has_element?(view, "#registry-rows", "Showing 101–101 of 101 tools")
      # The page stays on Refresh.
      click(view, "#registry header button", "Refresh")
      assert has_element?(view, "#registry-rows", "Showing 101–101 of 101 tools")

      view |> element("#registry-nodes") |> render_change(%{"node" => node})
      render_async(view, @timeout)
      assert has_element?(view, "#registry-rows", "Showing 1–100 of 101 tools")
    end
  end

  describe "called, but not here" do
    setup do: Cache.register(OrdersRouter)

    test "has what isn't in the registry, the last called first" do
      for _call <- 1..3, do: record(name: "find_order", seconds_ago: 22 * 60)
      record(name: "search_order", seconds_ago: 5)
      for blank <- [nil, "", " \n"], do: record(name: blank)
      record(method: "resources/read", name: "orders://")
      record(method: "a2a/push", name: "example.com")
      view = open()

      assert not_here(view) == [
               "search_order 1 5 s ago Removed, or a client has the name wrong",
               "No name 3 1 min ago A client sent none",
               "find_order 3 22 min ago Removed, or a client has the name wrong"
             ]

      click(view, "#registry .tabs button", "Resources")
      assert ["orders:// 1 1 min ago Removed, or a client has the URI wrong"] = not_here(view)
    end

    test "has only the last 20, and the start of a long name, as a client can send any" do
      long = String.duplicate("é", 5_000)
      for ending <- ["one", "two"], do: record(name: long <> ending, seconds_ago: 5)
      for n <- 1..30, do: record(name: "made up #{n}")
      view = open()

      assert length(not_here(view)) == 20
      assert has_element?(view, "#registry", "The 20 called last, of 32.")
      assert ["é" <> _ = one, "é" <> _ | _] = not_here(view)
      assert one =~ "… 1 5 s ago"
      refute render(view) =~ String.duplicate("é", 101)
    end
  end

  describe "without" do
    test "a router, says when Phantom has one's list" do
      record([])
      view = open()
      assert has_element?(view, "#registry", "No MCP router has had a request on #{node()}")
      refute has_element?(view, "#registry table")
      refute has_element?(view, "#registry .tabs")
    end

    test "recording, still has the list, and says how to turn it on" do
      Cache.register(OrdersRouter)
      view = open()

      assert has_element?(
               view,
               "#registry",
               "Phantom isn't recording calls, so Calls and Last called are empty."
             )

      assert has_element?(view, "#registry details", "config :phantom_mcp_dashboard, :history")

      assert ["refund_order The router approval_code, card.number, payers[].iban – –", _] =
               rows(view)
    end

    test "calls, says that they aren't in the history" do
      start_supervised!(Recorder)
      Cache.register(OrdersRouter)
      view = open()
      assert ["refund_order" <> _, "search_orders The router – 0 Not in history"] = rows(view)
      refute has_element?(view, "#registry", "isn't recording")
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_registry)
      on_exit(fn -> Peer.stop(peer, other) end)
      Cache.register(OrdersRouter)
      %{other: other}
    end

    defp start_dashboard(other) do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
    end

    test "says which node has a tool that isn't on every one", %{other: other} do
      start_dashboard(other)
      :ok = :erpc.call(other, Cache, :register, [OrdersRouter])
      :erpc.call(other, Cache, :add_tool, [OrdersRouter, runtime_tool("lookup_sku")])
      record([])
      now = System.system_time(:microsecond)
      call = %{at: now, method: "tools/call", name: "search_orders", outcome: :ok}
      :ok = :erpc.call(other, History, :record, [call])

      view = open("/runtime/registry?node=all")
      assert ["Tools 3, one not on every node" | _] = tabs(view)
      assert has_element?(view, "#registry .tabs span.warn", "one not on every node")

      assert [
               lookup,
               "refund_order The router approval_code, card.number, payers[].iban All 2 0" <> _,
               search
             ] =
               rows(view)

      assert lookup == "lookup_sku The running app – Only #{other} 0 Not in history"
      assert "search_orders The router – All 2 2 " <> _ = search
      assert has_element?(view, "#registry-items td.warn", "Only")

      # Which nodes have it isn't known from one of them.
      refute has_element?(open(), "#registry-items th", "Nodes")
    end

    test "says which one lacks a tool that more than one has", %{other: other} do
      {peer, third} = Peer.start(:dashboard_registry_third)
      on_exit(fn -> Peer.stop(peer, third) end)

      for node <- [other, third] do
        start_dashboard(node)
        :ok = :erpc.call(node, Cache, :register, [OrdersRouter])
      end

      for tool <- ["lookup_sku", "track_parcel"],
          node <- [node(), other],
          do: :erpc.call(node, Cache, :add_tool, [OrdersRouter, runtime_tool(tool)])

      view = open("/runtime/registry?node=all")
      assert ["Tools 4, 2 not on every node" | _] = tabs(view)
      assert ["lookup_sku The running app – Not on " <> lacks, refund | _] = rows(view)
      assert lacks =~ to_string(third)
      refute lacks =~ to_string(other)
      assert refund =~ "All 3"
    end

    test "doesn't take a node where the router had no request for one without its tools",
         %{other: other} do
      start_dashboard(other)
      view = open("/runtime/registry?node=all")
      assert ["Tools 2" | _] = tabs(view)
      refute has_element?(view, "#registry-items .warn")
      assert [refund, _search] = rows(view)

      assert refund ==
               "refund_order The router approval_code, card.number, payers[].iban #{node()} – –"

      assert has_element?(view, "#registry-not-loaded", to_string(other))
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      view = open("/runtime/registry?node=all")
      assert has_element?(view, "#registry [role=alert]", "Partial: #{other}: ")
      assert length(rows(view)) == 2

      forget_routers()
      view = open("/runtime/registry?node=all")
      assert has_element?(view, "#registry", "on the nodes that answered")

      view = open("/runtime/registry?node=#{other}")
      assert has_element?(view, "#registry [role=alert]", to_string(other))
      refute has_element?(view, "#registry", "No MCP router")
      refute has_element?(view, "#registry", "isn't recording")
    end
  end

  test "a field marked redact: true shows its name, and never its value" do
    Cache.register(MCPRouter)
    start_supervised!(Recorder)
    MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "s3cret"}))
    assert_receive {:conn, _conn}, @timeout
    :sys.get_state(Recorder)

    view = open()
    assert Enum.any?(rows(view), &(&1 =~ ~r/^secret The router token 1 /))
    refute render(view) =~ "s3cret"
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#registry [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/registry") |> response(403)
  end
end
