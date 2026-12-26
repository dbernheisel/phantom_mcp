defmodule Phantom.Dashboard.RegistryTest do
  # Uses the application's own history and every router's list, and starts nodes, which
  # every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Cache
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.Dashboard.RegistryReader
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
    test "has every tool by name, with who added it, its calls and the last" do
      Cache.register(OrdersRouter)
      Cache.add_tool(OrdersRouter, runtime_tool("lookup_sku"))
      record(seconds_ago: 150)
      record(seconds_ago: 5, outcome: :tool_error)
      view = open()

      assert has_element?(view, "#registry .meta > span", inspect(OrdersRouter))
      assert tabs(view) == ["Tools 3", "Prompts 1", "Resources 1"]

      assert rows(view) == [
               "lookup_sku The running app 0 Not in history",
               "refund_order The router 0 Not in history",
               "search_orders The router 2 5 s ago"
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
      assert rows(view) == ["summarize The router 1 5 s ago"]

      click(view, "#registry .tabs button", "Resources")
      assert rows(view) == ["orders://list/{id} The router 1 1 min ago"]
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

    test "says which router has each, with several" do
      Cache.register(OrdersRouter)
      refute has_element?(open(), "#registry-items th", "Router")
      Cache.register(MCPRouter)
      Cache.add_tool(MCPRouter, runtime_tool("search_orders"))
      record([])
      view = open()

      assert has_element?(view, "#registry header", "2 routers")
      assert has_element?(view, "#registry-items th", "Router")

      # The history doesn't have a call's router.
      assert [mcp, orders] = Enum.filter(rows(view), &(&1 =~ "search_orders"))
      assert mcp =~ "search_orders #{inspect(MCPRouter)} The running app 1 "
      assert orders =~ "search_orders #{inspect(OrdersRouter)} The router 1 "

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

  describe "sorted" do
    defp sorted_by(view, table), do: texts(view, "#registry-#{table} th[aria-sort]")
    defp names(rows), do: Enum.map(rows, &(&1 |> String.split() |> hd()))

    test "opens by name, which its header marks" do
      Cache.register(OrdersRouter)
      record([])
      view = open()
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Tool")
      assert names(rows(view)) == ["refund_order", "search_orders"]
    end

    test "sorts by each column before it cuts to 100" do
      Cache.register(OrdersRouter)
      Cache.add_tool(OrdersRouter, for(n <- 100..198, do: runtime_tool("a_tool_#{n}")))
      for _call <- 1..10, do: record(name: "a_tool_100", seconds_ago: 3_600)
      for _call <- 1..9, do: record(name: "search_orders", seconds_ago: 5)
      view = open()
      refute "search_orders" in names(rows(view))

      # By number, as "9" is after "10".
      click(view, "#registry-items th button", "Calls")
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Calls")
      assert length(rows(view)) == 100
      refute "a_tool_100" in names(rows(view))
      click(view, "#registry-items th button", "Calls")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Calls")
      assert ["a_tool_100", "search_orders" | _] = names(rows(view))

      # By time, with those never called last either way.
      click(view, "#registry-items th button", "Last called")
      assert ["a_tool_100", "search_orders" | _] = names(rows(view))
      click(view, "#registry-items th button", "Last called")
      assert ["search_orders", "a_tool_100" | _] = names(rows(view))

      click(view, "#registry-items th button", "Added by")
      assert ["The router", "The router", "The running app" | _] = added_by(view)
      click(view, "#registry-items th button", "Added by")
      assert added_by(view) == List.duplicate("The running app", 99) ++ ["The router"]

      click(view, "#registry-items th button", "Tool")
      click(view, "#registry-items th button", "Tool")
      assert ["search_orders", "refund_order", "a_tool_198" | _] = names(rows(view))
      assert sorted_by(view, "items") == ["Tool"]
    end

    defp added_by(view), do: texts(view, "#registry-items tbody td:nth-child(2)")

    test "starts at the first page, and stays on Refresh, another kind and all nodes" do
      Cache.register(OrdersRouter)
      Cache.add_tool(OrdersRouter, for(n <- 100..198, do: runtime_tool("a_tool_#{n}")))
      record([])
      view = open()
      click(view, "#registry-rows button", "Next")
      click(view, "#registry-items th button", "Calls")
      click(view, "#registry-items th button", "Calls")
      assert has_element?(view, "#registry-rows", "Showing 1–100 of 101 tools")
      assert ["search_orders" | _] = names(rows(view))

      click(view, "#registry header button", "Refresh")
      assert ["search_orders" | _] = names(rows(view))

      for node <- ["all", to_string(node())] do
        view |> element("#registry-nodes") |> render_change(%{"node" => node})
        render_async(view, @timeout)
        assert has_element?(view, "#registry-items th[aria-sort=descending]", "Calls")
        assert ["search_orders" | _] = names(rows(view))
      end

      click(view, "#registry .tabs button", "Prompts")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Calls")
    end

    test "opens by router and then name with several, which the Router header marks" do
      Cache.register(OrdersRouter)
      Cache.register(MCPRouter)
      record([])
      view = open()

      assert sorted_by(view, "items") == ["Router"]
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Router")
      opened = routers_and_names(view)
      assert opened == Enum.sort(opened)

      click(view, "#registry-items th button", "Router")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Router")
      assert [[router, "refund_order"], [router, "search_orders"] | _] = routers_and_names(view)
      assert router == inspect(OrdersRouter)
    end

    test "sorts over all routers before it cuts to 100" do
      Cache.register(OrdersRouter)
      Cache.register(MCPRouter)
      Cache.add_tool(MCPRouter, for(n <- 100..198, do: runtime_tool("a_tool_#{n}")))
      for _call <- 1..2, do: record(name: "search_orders", seconds_ago: 60)
      record(name: "secret")
      view = open()
      refute "search_orders" in names(rows(view))

      for _twice <- 1..2, do: click(view, "#registry-items th button", "Calls")
      assert ["search_orders", "secret" | _] = names(rows(view))

      # From both, by name.
      for _twice <- 1..2, do: click(view, "#registry-items th button", "Tool")
      names = names(rows(view))
      assert names == Enum.sort(names, :desc)
      assert "refund_order" in names and "secret" in names
    end

    test "opens by name when the routers sorted by aren't there any more" do
      Cache.register(OrdersRouter)
      Cache.register(MCPRouter)
      view = open()
      click(view, "#registry-items th button", "Router")

      forget_routers()
      Cache.register(OrdersRouter)
      click(view, "#registry header button", "Refresh")
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Tool")
      assert names(rows(view)) == ["refund_order", "search_orders"]
      click(view, "#registry-items th button", "Tool")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Tool")
    end

    defp routers_and_names(view) do
      [
        texts(view, "#registry-items tbody td:nth-child(2)"),
        texts(view, "#registry-items tbody td:nth-child(1)")
      ]
      |> Enum.zip_with(& &1)
    end

    test "sorts what isn't here too, on its own, before it cuts to 20" do
      Cache.register(OrdersRouter)
      for _call <- 1..3, do: record(name: "a most called", seconds_ago: 3_600)
      for n <- 10..40, do: record(name: "made up #{n}", seconds_ago: n)
      record(name: nil, seconds_ago: 60)
      view = open()
      not_here = fn -> view |> texts("#registry-not-here tbody td:first-child") end

      assert has_element?(view, "#registry-not-here th[aria-sort=descending]", "Last called")
      assert hd(not_here.()) == "made up 10"
      refute "a most called" in not_here.()

      for {title, direction, first, said} <- [
            {"Tool", "ascending", "a most called", "The first 20 by name, of 33."},
            {"Tool", "descending", "made up 40", "The last 20 by name, of 33."},
            {"Calls", "ascending", "made up 10", "The 20 called least, of 33."},
            {"Calls", "descending", "a most called", "The 20 called most, of 33."},
            {"Last called", "ascending", "a most called", "The 20 called longest ago, of 33."},
            {"Last called", "descending", "made up 10", "The 20 called last, of 33."}
          ] do
        click(view, "#registry-not-here th button", title)
        assert has_element?(view, "#registry-not-here th[aria-sort=#{direction}]", title)
        if title != "Calls" or direction == "descending", do: assert(hd(not_here.()) == first)
        assert has_element?(view, "#registry", said)
      end

      # The other table keeps its own.
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Tool")
    end
  end

  test "the reader sorts by a column it has, and rejects another" do
    Cache.register(OrdersRouter)
    record(name: "refund_order")
    args = %{"nodes" => [to_string(node())]}
    sorts = %{"sort" => {"calls", :desc}, "not_here_sort" => {"name", :asc}}

    assert {:ok, %{kinds: %{tools: %{items: [%{name: "refund_order"}, _]}}}} =
             RegistryReader.read(Map.merge(args, sorts), [])

    for sort <- ["sort", "not_here_sort"] do
      sorts = Map.put(sorts, sort, {"colour", :asc})
      assert {:error, message} = RegistryReader.read(Map.merge(args, sorts), [])
      assert message =~ ~s(Can't sort by "colour", only by name, )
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

      assert ["refund_order The router – –", _] =
               rows(view)
    end

    test "calls, says that they aren't in the history" do
      start_supervised!(Recorder)
      Cache.register(OrdersRouter)
      view = open()
      assert ["refund_order" <> _, "search_orders The router 0 Not in history"] = rows(view)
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
               "refund_order The router All 2 0" <> _,
               search
             ] =
               rows(view)

      assert lookup == "lookup_sku The running app Only #{other} 0 Not in history"
      assert "search_orders The router All 2 2 " <> _ = search
      assert has_element?(view, "#registry-items td.warn", "Only")

      # Which nodes have it isn't known from one of them.
      refute has_element?(open(), "#registry-items th", "Nodes")
    end

    test "sorts by how many nodes have it, and one opens by name again", %{other: other} do
      start_dashboard(other)
      :ok = :erpc.call(other, Cache, :register, [OrdersRouter])
      :erpc.call(other, Cache, :add_tool, [OrdersRouter, runtime_tool("track_parcel")])
      view = open("/runtime/registry?node=all")

      click(view, "#registry-items th button", "Nodes")
      assert ["track_parcel" <> _, "refund_order" <> _, "search_orders" <> _] = rows(view)
      click(view, "#registry-items th button", "Nodes")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Nodes")
      assert ["refund_order" <> _, "search_orders" <> _, "track_parcel" <> _] = rows(view)

      view |> element("#registry-nodes") |> render_change(%{"node" => to_string(other)})
      render_async(view, @timeout)
      assert has_element?(view, "#registry-items th[aria-sort=ascending]", "Tool")
      assert ["refund_order" <> _, "search_orders" <> _, "track_parcel" <> _] = rows(view)

      # The other way from the order shown.
      click(view, "#registry-items th button", "Tool")
      assert has_element?(view, "#registry-items th[aria-sort=descending]", "Tool")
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
      assert ["lookup_sku The running app Not on " <> lacks, refund | _] = rows(view)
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
               "refund_order The router #{node()} – –"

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

  test "a field marked redact: true never appears" do
    Cache.register(MCPRouter)
    start_supervised!(Recorder)
    MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "s3cret"}))
    assert_receive {:conn, _conn}, @timeout
    :sys.get_state(Recorder)

    view = open()
    assert Enum.any?(rows(view), &(&1 =~ ~r/^secret The router 1 /))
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
