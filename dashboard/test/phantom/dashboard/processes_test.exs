defmodule Phantom.Dashboard.ProcessesTest do
  # Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Components
  alias Phantom.Dashboard.Processes
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.DashboardTest.Busy
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  doctest ProcessReader

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text \\ nil) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  defp busy(name, waiting, node \\ node()) do
    pid = Busy.start(name, node, waiting)
    on_exit(fn -> if node == node(), do: Busy.kill(pid) end)
    pid
  end

  defp peer(name) do
    {peer, node} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, node) end)
    node
  end

  # The runtime lists a monitor's process each time it monitors: with this many,
  # the row is larger than the page reads.
  @too_many 100_000

  defp watch(pid, times \\ 1) do
    watcher = Busy.watch(pid, times)
    on_exit(fn -> Busy.kill(watcher) end)
  end

  defp called_from_bare_node(name) do
    {peer, other} = Peer.start_bare(:"#{name}_caller")
    on_exit(fn -> Peer.stop(peer, other) end)
    Busy.called_from(other, name, 150)
    other
  end

  # The cells of a row of the process's table, by its heading.
  defp cells(view, heading) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".matrix tbody tr")
    |> Enum.find(&(&1 |> LazyHTML.query("th") |> LazyHTML.text() == heading))
    |> LazyHTML.query("td")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp source(view) do
    [source] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[phx-hook=RuntimeMap]")
      |> LazyHTML.attribute("data-source")

    source
  end

  describe "the table" do
    test "has the processes with the most messages waiting first" do
      busy(:dashboard_piling, 1_200)
      busy(:dashboard_slow, 150)
      view = open("/runtime/processes")

      assert has_element?(
               view,
               "header .meta",
               ~r/Top 100 of [\d,]+, most messages waiting first/
             )

      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_piling")
      assert has_element?(view, "tbody tr:nth-child(1) td.hot", "1,200")
      assert has_element?(view, "tbody tr:nth-child(2) td.warn", "150")
      assert has_element?(view, "th[aria-sort=descending]", "Messages waiting")
      refute has_element?(view, "th", "Node")
      refute has_element?(view, ".notes", "Showing")
    end

    test "sorts by each column it can, ascending and then descending" do
      view = open("/runtime/processes")

      for {title, fewest, most} <- [
            {"Memory", "least memory first", "most memory first"},
            {"Heap (words)", "least heap first", "most heap first"},
            {"Reductions", "fewest reductions first", "most reductions first"},
            {"Messages waiting", "fewest messages waiting first", "most messages waiting first"}
          ] do
        click(view, "th button", title)
        assert has_element?(view, "th[aria-sort=ascending]", title)
        assert has_element?(view, "header .meta", fewest)

        click(view, "th button", title)
        assert has_element?(view, "th[aria-sort=descending]", title)
        assert has_element?(view, "header .meta", most)
        refute has_element?(view, "th[aria-sort] ~ th[aria-sort]")
      end
    end

    test "sorts the default column ascending first when it's picked" do
      view = open("/runtime/processes")
      assert has_element?(view, "th[aria-sort=descending]", "Messages waiting")
      click(view, "th button", "Messages waiting")
      assert has_element?(view, "th[aria-sort=ascending]", "Messages waiting")
    end

    test "sorts before it cuts to 100" do
      busy(:dashboard_past_the_cut, 1_200)
      view = open("/runtime/processes")
      assert has_element?(view, "tbody tr", ":dashboard_past_the_cut")

      click(view, "th button", "Messages waiting")
      assert has_element?(view, "header .meta", ~r/Top 100 of [\d,]+, fewest messages/)
      refute has_element?(view, "tbody tr", ":dashboard_past_the_cut")
    end

    test "keeps the sort on Refresh and on another node" do
      other = peer(:dashboard_sort_kept)
      view = open("/runtime/processes")
      click(view, "th button", "Memory")

      click(view, "header button", "Refresh")
      assert has_element?(view, "th[aria-sort=ascending]", "Memory")

      view |> element("#processes-nodes") |> render_change(%{"node" => to_string(other)})
      render_async(view, @timeout)
      assert has_element?(view, "#processes-nodes option[selected]", to_string(other))
      assert has_element?(view, "th[aria-sort=ascending]", "Memory")
      assert has_element?(view, "header .meta", "least memory first")
    end

    test "sorts by heap size, and draws the largest heaps" do
      pid = busy(:dashboard_large_heap, 0)
      :sys.resume(pid)
      :ok = Agent.update(pid, Busy, :grow_heap, [5_000_000])
      {:total_heap_size, words} = Process.info(pid, :total_heap_size)

      view = open("/runtime/processes")
      for _ascending_then_descending <- 1..2, do: click(view, "th button", "Heap (words)")
      assert has_element?(view, "th[aria-sort=descending]", "Heap (words)")
      assert has_element?(view, "header .meta", "most heap first")
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_large_heap")
      assert has_element?(view, "tbody tr:nth-child(1) td.num", Components.format_rounded(words))

      click(view, ".seg button", "Map")
      assert has_element?(view, "header .meta", "The 5 with the most heap")
      assert source(view) =~ "#{Components.format_rounded(words)} words of heap"
    end

    defp importing(name, waiting \\ 0, node \\ node()) do
      labeled(name, {:import_job, 42}, waiting, node)
    end

    defp labeled(name, label, waiting, node \\ node()) do
      opts = if name, do: [name: name], else: []
      {:ok, pid} = :erpc.call(node, Agent, :start, [Map, :new, [], opts])
      :ok = Agent.update(pid, Busy, :label, [label])
      on_exit(fn -> if node == node(), do: Busy.kill(pid) end)
      Busy.pile_up(pid, waiting)
    end

    defp first_button(view) do
      view |> element("tbody tr:nth-child(1) button") |> render() |> text()
    end

    defp heading(view), do: view |> element("h1") |> render() |> text()
    defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

    test "shows a label first, with the name or the pid in parentheses" do
      importing(:dashboard_importer, 3_000)
      view = open("/runtime/processes")
      assert first_button(view) == "{:import_job, 42} (:dashboard_importer)"

      pid = importing(nil, 4_000)
      click(view, "header button", "Refresh")
      assert first_button(view) == "{:import_job, 42} (#{inspect(pid)})"
    end

    test "shows only the name or the pid without a label" do
      busy(:dashboard_unlabeled, 3_000)
      view = open("/runtime/processes")
      assert first_button(view) == ":dashboard_unlabeled"

      {:ok, pid} = Agent.start(Map, :new, [])
      on_exit(fn -> Busy.kill(pid) end)
      Busy.pile_up(pid, 4_000)
      click(view, "header button", "Refresh")
      assert first_button(view) == inspect(pid)
    end

    test "has the label in full, and no column for it" do
      importing(:dashboard_masked, 2_000)
      view = open("/runtime/processes")
      assert has_element?(view, "tbody tr:nth-child(1)", "{:import_job, 42}")
      refute has_element?(view, "th", "Label")

      click(view, "tbody tr:nth-child(1) button")
      assert heading(view) == "{:import_job, 42} (:dashboard_masked)"
      assert cells(view, "Label") == ["{:import_job, 42}"]
    end

    test "names each process's node while it shows all of them" do
      other = peer(:dashboard_listed)
      busy(:dashboard_elsewhere, 1_500, other)
      view = open("/runtime/processes?node=all")

      assert has_element?(view, "th", "Node")
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_elsewhere")
      assert has_element?(view, "tbody tr:nth-child(1)", to_string(other))
    end
  end

  describe "one LiveView's processes" do
    # A process with the label that LiveView gives those that run `live_view`.
    defp running(live_view, name, waiting \\ 0, node \\ node()) do
      pid = Busy.start(name, node, 0)
      :sys.resume(pid)
      :ok = Agent.update(pid, Busy, :label, [{Phoenix.LiveView, live_view, "lv:phx-1"}])
      Busy.pile_up(pid, waiting)
      on_exit(fn -> if node == node(), do: Busy.kill(pid) end)
    end

    test "are the only ones listed, without those of a name that ends the same" do
      running(ShopWeb.HomeLive, :dashboard_shop)
      running(MyApp.ShopWeb.HomeLive, :dashboard_other_shop)
      busy(:dashboard_not_live, 2_000)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive")

      assert has_element?(view, "h1", "ShopWeb.HomeLive")
      assert has_element?(view, "header .meta", ~r/^\s*1 process, most messages waiting first/)
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_shop")
      refute has_element?(view, "tbody tr:nth-child(2)")
    end

    test "stay the only ones when sorted, drawn, and read on another node" do
      other = peer(:dashboard_live_elsewhere)
      running(ShopWeb.HomeLive, :dashboard_shop_here, 5)
      running(ShopWeb.HomeLive, :dashboard_shop_there, 5, other)
      busy(:dashboard_not_live, 2_000)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive")

      click(view, "th button", "Memory")
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_shop_here")
      refute has_element?(view, "tbody tr:nth-child(2)")

      view |> element("#processes-nodes") |> render_change(%{"node" => to_string(other)})
      path = assert_patch(view)
      assert URI.decode_query(URI.parse(path).query)["live_view"] == "ShopWeb.HomeLive"
      render_async(view, @timeout)
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_shop_there")
      refute has_element?(view, "tbody tr:nth-child(2)")

      click(view, ".seg button", "Map")
      assert has_element?(view, "h1", "ShopWeb.HomeLive")
      assert source(view) =~ "dashboard_shop_there"
      refute source(view) =~ "dashboard_not_live"
    end

    test "are sorted over all nodes together, both ways" do
      other = peer(:dashboard_live_sorted)
      running(ShopWeb.HomeLive, :dashboard_waiting_9, 9)
      running(ShopWeb.HomeLive, :dashboard_waiting_10, 10, other)
      running(ShopWeb.HomeLive, :dashboard_waiting_100, 100)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive&node=all")
      assert waiting(view) == ["100", "10", "9"]

      click(view, "th button", "Messages waiting")
      assert waiting(view) == ["9", "10", "100"]
    end

    defp waiting(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("tbody td:nth-child(4)")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    test "lead back to all of them" do
      running(ShopWeb.HomeLive, :dashboard_shop_left)
      busy(:dashboard_not_live, 2_000)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive")

      click(view, "header button", "All processes")
      assert_patch(view, "/runtime/processes")
      assert has_element?(view, "h1", "Processes")
      assert has_element?(view, "tbody tr:nth-child(1)", ":dashboard_not_live")
      refute has_element?(view, "header button", "All processes")
    end

    test "say so on the map only when none is running" do
      other = peer(:dashboard_live_nowhere)
      running(ShopWeb.HomeLive, :dashboard_shop_idle)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive")
      click(view, ".seg button", "Map")
      assert has_element?(view, "#processes p", "The map is empty because")
      refute has_element?(view, "#processes p", "No process is running this LiveView.")

      for order <- ["Messages waiting", "Memory"] do
        view = open("/runtime/processes?live_view=ShopWeb.HomeLive&node=#{node()}")
        click(view, "th button", order)
        click(view, ".seg button", "Map")
        view |> element("#processes-nodes") |> render_change(%{"node" => to_string(other)})
        render_async(view, @timeout)
        assert has_element?(view, "#processes p", "No process is running this LiveView.")
        refute has_element?(view, "#processes p", "The map is empty")
      end
    end

    test "say so when none is running, for any name in the address" do
      for name <- ["ShopWeb.GoneLive", "%7B*%7D", ""] do
        view = open("/runtime/processes?live_view=#{name}")
        assert has_element?(view, "#processes p", "No process is running this LiveView.")
        refute has_element?(view, "table")
      end
    end
  end

  describe "the box that finds processes by a part of their name" do
    defp find(view, name) do
      view |> element("#processes-find") |> render_submit(%{"name" => name})
      render_async(view, @timeout)
    end

    defp rows(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("tbody tr button")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    test "finds a registered name that the top 100 doesn't have" do
      for index <- 1..100, do: busy(:"dashboard_crowd_#{index}", 1)
      busy(:dashboard_hidden_pricing, 0)
      view = open("/runtime/processes")
      assert length(rows(view)) == 100
      refute has_element?(view, "tbody tr", ":dashboard_hidden_pricing")

      find(view, "Hidden_Pric")
      assert rows(view) == [":dashboard_hidden_pricing"]
      assert has_element?(view, "header .meta", ~r/^\s*1 process, most messages waiting first/)
    end

    test "finds a part of a label" do
      importing(:dashboard_label_found)
      view = open("/runtime/processes")
      find(view, " import_job, 42 ")
      assert rows(view) == ["{:import_job, 42} (:dashboard_label_found)"]
    end

    test "finds a part of an initial call" do
      {:ok, pid} = Agent.start(URI, :new!, ["/"])
      on_exit(fn -> Busy.kill(pid) end)
      view = open("/runtime/processes")
      find(view, "uri.new!")
      assert rows(view) == [inspect(pid)]
    end

    test "shows the top 100 again when it's empty" do
      busy(:dashboard_found_first, 0)

      for empty <- ["", "  "] do
        view = open("/runtime/processes?name=dashboard_found_first")
        assert rows(view) == [":dashboard_found_first"]

        find(view, empty)
        assert_patch(view, "/runtime/processes")
        assert has_element?(view, "header .meta", ~r/Top 100 of [\d,]+/)
        refute has_element?(view, "header button", "All processes")
      end
    end

    test "is empty for an empty name in the address" do
      view = open("/runtime/processes?name=")
      assert has_element?(view, "header .meta", ~r/Top 100 of [\d,]+/)
    end

    test "keeps the name in the address, and in the box while it reads" do
      busy(:dashboard_addressed, 0)
      view = open("/runtime/processes")
      view |> element("#processes-find") |> render_submit(%{"name" => "dashboard_address"})
      assert_patch(view, "/runtime/processes?name=dashboard_address")
      assert has_element?(view, "#processes-find input[value=dashboard_address]")
      render_async(view, @timeout)

      click(view, "tbody tr:nth-child(1) button")
      assert has_element?(view, "h1", ":dashboard_addressed")
      refute has_element?(view, "#processes-find")
    end

    test "keeps the name on another node, sorted, drawn and on Refresh" do
      other = peer(:dashboard_found_elsewhere)
      busy(:dashboard_found_here, 5)
      busy(:dashboard_found_there, 5, other)
      view = open("/runtime/processes?name=dashboard_found")
      assert rows(view) == [":dashboard_found_here"]

      view |> element("#processes-nodes") |> render_change(%{"node" => to_string(other)})
      path = assert_patch(view)
      assert URI.decode_query(URI.parse(path).query)["name"] == "dashboard_found"
      render_async(view, @timeout)
      assert rows(view) == [":dashboard_found_there"]

      click(view, "th button", "Memory")
      click(view, "header button", "Refresh")
      assert rows(view) == [":dashboard_found_there"]

      click(view, ".seg button", "Map")
      assert has_element?(view, "#processes-find input[value=dashboard_found]")
      assert source(view) =~ "dashboard_found_there"
      assert has_element?(view, "header .meta", "The 1 with the most memory")
    end

    test "says when it finds none, and leads back to all of them" do
      view = open("/runtime/processes")
      none = "No process has “dashboard_nowhere” in its label, registered name or initial call."

      for show <- ["Table", "Map"] do
        click(view, ".seg button", show)
        find(view, "dashboard_nowhere")
        assert has_element?(view, "#processes p", none)
        refute has_element?(view, "#processes p", "The map is empty")
      end

      click(view, "header button", "All processes")
      assert_patch(view, "/runtime/processes")
      refute has_element?(view, "#processes p", none)
    end

    test "finds only among the processes of a LiveView whose processes are listed" do
      running(ShopWeb.HomeLive, :dashboard_shop_one)
      running(ShopWeb.HomeLive, :dashboard_shop_two)
      busy(:dashboard_shop_two_not_live, 0)
      view = open("/runtime/processes?live_view=ShopWeb.HomeLive")

      find(view, "shop_two")
      assert [only] = rows(view)
      assert only =~ "(:dashboard_shop_two)"
      assert has_element?(view, "h1", "ShopWeb.HomeLive")

      find(view, "dashboard_nowhere")
      assert has_element?(view, "#processes p", "No process of this LiveView has “dashboard_now")
    end

    test "works in a LiveView of the application's own" do
      busy(:dashboard_found_alone, 0)
      session = %{"page" => Processes}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      render_async(view, @timeout)

      view |> element("#page-find") |> render_submit(%{"name" => "found_alone"})
      render_async(view, @timeout)
      assert rows(view) == [":dashboard_found_alone"]

      click(view, "header button", "All processes")
      assert has_element?(view, "header .meta", ~r/Top 100 of [\d,]+/)
    end
  end

  describe "one process" do
    test "a named one has a column for each node, with its health on top" do
      other = peer(:dashboard_column)
      busy(:dashboard_pricing, 1_200)
      busy(:dashboard_pricing, 0, other)
      view = open("/runtime/processes")

      click(view, "tbody tr:nth-child(1) button")
      assert_patch(view)
      assert has_element?(view, "h1", ":dashboard_pricing")
      assert has_element?(view, ".matrix thead th:nth-child(2)", to_string(node()))
      assert has_element?(view, ".matrix thead th:nth-child(3)", to_string(other))
      assert has_element?(view, ".matrix tbody tr:first-child th", "Health")
      assert cells(view, "Health") == ["Act now: messages are piling up", "Fine"]
      assert cells(view, "Messages waiting") == ["1,200", "0"]
      assert has_element?(view, ".matrix td.hot", "1,200")
      assert has_element?(view, "h2", "Around it on #{node()}")
    end

    test "has what the mockup's detail has" do
      busy(:dashboard_detail, 0)
      view = open("/runtime/processes?process=:dashboard_detail")

      assert cells(view, "Running") == [":gen_server.loop/5"] or
               cells(view, "Running") == [":sys.suspend_loop_hib/6"] or
               match?([":sys." <> _], cells(view, "Running"))

      assert [_, _] = cells(view, "Group leader") |> hd() |> String.split("#PID<")
      assert cells(view, "Stack size") |> hd() =~ ~r/^[\d,]+ words$/

      assert cells(view, "Garbage collection") |> hd() =~
               ~r/^minor [\d,]+, full sweep after 65,535$/

      assert cells(view, "Error handler") == ["error_handler"]
      assert cells(view, "Suspending") == ["0 processes"]
    end

    test "says where a named one isn't running" do
      other = peer(:dashboard_without)
      busy(:dashboard_only_here, 150)
      view = open("/runtime/processes?process=:dashboard_only_here&node=#{other}")

      assert cells(view, "Health") == ["Soon: messages are waiting", "Not running here"]
      assert has_element?(view, "#processes", ":dashboard_only_here isn't running on #{other}")
    end

    test "picking a column draws what's around the process on that node" do
      other = peer(:dashboard_around)
      busy(:dashboard_shared, 0)
      other |> then(&busy(:dashboard_shared, 0, &1)) |> watch()

      view = open("/runtime/processes?process=:dashboard_shared")
      assert has_element?(view, "th[aria-current]", to_string(node()))
      refute source(view) =~ "monitors"

      click(view, ".matrix thead button", to_string(other))
      assert_patch(view)
      assert has_element?(view, "th[aria-current]", to_string(other))
      assert has_element?(view, "h2", "Around it on #{other}")
      assert source(view) =~ "-. monitors .->"
      assert cells(view, "Monitored by") == ["0 processes", "1 process"]
    end

    test "draws the node where the most messages wait while all are picked" do
      other = peer(:dashboard_busiest)
      busy(:dashboard_worst, 5)
      busy(:dashboard_worst, 200, other)
      view = open("/runtime/processes?process=:dashboard_worst&node=all")
      assert has_element?(view, "h2", "Around it on #{other}")
    end

    test "draws who supervises it and what it supervises" do
      name = :dashboard_supervisor

      agent = %{
        id: :agent,
        start: {Agent, :start_link, [Map, :new, [], [name: :dashboard_child]]}
      }

      start_supervised!(%{
        id: name,
        start: {Supervisor, :start_link, [[agent], [strategy: :one_for_one, name: name]]},
        type: :supervisor
      })

      view = open("/runtime/processes?process=:dashboard_child")
      assert source(view) =~ ~r/link_p0_0\["#58;dashboard_supervisor"\]/
      assert source(view) =~ "link_p0_0 --> p0\n"
      refute source(view) =~ "---"
      assert has_element?(view, "[data-label*='Supervised by :dashboard_supervisor.']")

      view = open("/runtime/processes?process=:dashboard_supervisor")
      assert has_element?(view, "[data-label*='Supervises :dashboard_child.']")
    end

    test "draws a process related in two ways once" do
      # Task.async/1 both links and monitors.
      start_supervised!(
        {Agent, fn -> Task.async(Process, :sleep, [:infinity]) end}
        |> Supervisor.child_spec(
          start:
            {Agent, :start_link,
             [Task, :async, [Process, :sleep, [:infinity]], [name: :dashboard_async]]}
        )
      )

      source = source(open("/runtime/processes?process=:dashboard_async"))
      assert [_once] = Regex.scan(~r/Process.sleep/, source)
      assert [_, task] = Regex.run(~r/(link_p0_\d+)\["Process.sleep/, source)
      assert source =~ "p0 --- #{task}\n"
      assert source =~ "p0 -. monitors .-> #{task}\n"
    end

    test "draws each of the many that wait on one, up to 250" do
      pid = busy(:dashboard_awaited, 0)
      for _watcher <- 1..60, do: watch(pid)
      view = open("/runtime/processes?process=:dashboard_awaited")
      assert cells(view, "Monitored by") == ["60 processes"]
      assert length(Regex.scan(~r/^apart_p0_\d+ -\. monitors \.-> p0$/m, source(view))) == 60
      refute source(view) =~ "more process"
      refute source(view) =~ "subgraph"

      for _watcher <- 1..200, do: watch(pid)
      click(view, "#processes header button", "Refresh")
      assert source(view) =~ "10 more processes"
    end

    test "an unnamed one has a single column, on its own node" do
      other = peer(:dashboard_unnamed)
      {:ok, pid} = :erpc.call(other, Agent, :start, [Map, :new, []])
      Busy.pile_up(pid, 3_000)

      view = open("/runtime/processes?node=all")
      click(view, "tbody tr:nth-child(1) button")
      local = :erpc.call(other, Kernel, :inspect, [pid])
      assert has_element?(view, "h1", local)
      assert cells(view, "Process") == [local]
      assert cells(view, "Messages waiting") == ["3,000"]
      assert has_element?(view, ".matrix thead th:nth-child(2)", to_string(other))
      refute has_element?(view, ".matrix thead th:nth-child(3)")
      refute has_element?(view, "#processes-nodes")
    end

    test "has its label in the title, opened by its name or by its pid" do
      pid = importing(:dashboard_titled)

      for ref <- [":dashboard_titled", inspect(pid)] do
        view = open("/runtime/processes?#{URI.encode_query(process: ref)}")
        assert heading(view) == "{:import_job, 42} (:dashboard_titled)"
      end
    end

    test "has only its name in the title when its label differs between nodes" do
      other = peer(:dashboard_roles)
      labeled(:dashboard_role, :leader, 0)
      labeled(:dashboard_role, :follower, 0, other)
      view = open("/runtime/processes?process=:dashboard_role")
      assert heading(view) == ":dashboard_role"
      assert cells(view, "Label") == [":leader", ":follower"]
    end

    test "says when it's gone, and goes back to the list" do
      view = open("/runtime/processes?process=%23PID<0.999999.0>")
      assert has_element?(view, "#processes", "isn't running")

      click(view, "header button", "All processes")
      assert_patch(view, "/runtime/processes")
      assert has_element?(view, "h1", "Processes")
      assert has_element?(view, "tbody tr")
    end

    test "a node that times out is named beside the others' columns" do
      {os_pid, stuck} = Peer.start_stuck(:dashboard_stuck_process)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)
      busy(:dashboard_partial, 0)
      view = open("/hurried/processes?process=:dashboard_partial")

      assert has_element?(view, "[role=alert]", "Partial: #{stuck} timed out after 1 s")
      assert cells(view, "Health") == ["Fine", "Didn't answer"]
    end

    test "says it isn't running only of the nodes that answered" do
      {os_pid, stuck} = Peer.start_stuck(:dashboard_stuck_absent)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)
      view = open("/hurried/processes?process=:dashboard_absent&node=all")

      assert cells(view, "Health") == ["Not running here", "Didn't answer"]
      assert has_element?(view, "#processes p", ~r/isn't running on #{node()}\.$/)

      view = open("/hurried/processes?process=:dashboard_absent&node=#{stuck}")
      refute has_element?(view, "#processes p", "isn't running")
    end

    test "agrees with its table while another node's column is read" do
      {_peer, other} = Peer.start(:dashboard_slow_column)
      busy(:dashboard_only_there, 0, other)
      view = open("/hurried/processes?process=:dashboard_only_there")
      assert cells(view, "Health") == ["Not running here", "Fine"]
      assert has_element?(view, "#processes p", "isn't running on #{node()}")

      os_pid = Peer.stick(other)
      on_exit(fn -> Peer.kill(os_pid, other) end)
      view |> element(".matrix thead button", to_string(other)) |> render_click()
      assert cells(view, "Health") == ["Not running here", "Fine"]
      refute has_element?(view, "#processes p", "isn't running on #{other}")

      render_async(view, @timeout)
      assert cells(view, "Health") == ["Not running here", "Didn't answer"]
      refute has_element?(view, "#processes p", "isn't running on #{other}")
    end

    test "says why one that's too large isn't shown" do
      :dashboard_monitored |> busy(0) |> watch(@too_many)
      view = open("/runtime/processes?process=:dashboard_monitored")

      assert cells(view, "Health") == ["Too large to show"]

      assert has_element?(
               view,
               ".notes",
               "#{node()}: the process has too many links and monitors"
             )

      refute has_element?(view, "[role=alert]")
      refute has_element?(view, "#processes", "isn't running")
      refute has_element?(view, ".notes", "Showing 0")
    end

    test "counts a caller that couldn't be read, on a node without phantom_mcp" do
      other = called_from_bare_node(:dashboard_called)
      view = open("/runtime/processes?process=:dashboard_called")

      assert cells(view, "Monitored by") == ["1 process", ""]
      assert cells(view, "Health") == ["Soon: messages are waiting", "Couldn't be read"]
      refute has_element?(view, "#processes", "isn't running on #{other}")
      assert source(view) =~ "1 process that couldn#39;t be read"
      assert source(view) =~ "-. monitors .-> warn_p0\n"
      label = "Monitored by 1 process that couldn't be read."
      assert has_element?(view, ~s([data-label*="#{label}"]))
    end

    test "one whose read raises isn't taken as not running" do
      pid = busy(:dashboard_unreadable, 0)
      :sys.resume(pid)

      Agent.update(pid, fn state -> Process.put(:"$ancestors", [self() | :malformed]) && state end)

      view = open("/runtime/processes?process=:dashboard_unreadable")

      assert cells(view, "Health") == ["Couldn't be read"]
      refute has_element?(view, "#processes", "isn't running")
    end

    test "opens and closes alone in the host's own LiveView" do
      busy(:dashboard_embedded, 1_000)

      {:ok, view, _html} =
        live_isolated(build_conn(), PageLive, session: %{"page" => Processes})

      render_async(view, @timeout)
      click(view, "tbody tr:nth-child(1) button")
      assert has_element?(view, "h1", ":dashboard_embedded")

      # In words, since the host hasn't said where the script is that draws maps.
      refute has_element?(view, "[phx-hook]")
      assert has_element?(view, "#page", "Nothing is linked to it")

      click(view, "header button", "All processes")
      assert has_element?(view, "h1", "Processes")
    end
  end

  describe "the map" do
    test "draws the few with messages waiting, and who monitors them, inside their node" do
      pid = busy(:dashboard_mapped, 900)
      watch(pid)
      for number <- 1..6, do: busy(:"dashboard_mapped_#{number}", 10 + number)

      view = open("/runtime/processes")
      click(view, ".seg button", "Map")
      assert has_element?(view, ".seg button[aria-pressed=true]", "Map")

      assert has_element?(
               view,
               "header .meta",
               "The 5 with the most messages waiting, and who monitors them"
             )

      refute has_element?(view, "table")

      source = source(view)
      assert source =~ "subgraph"
      assert source =~ ~r/warn_\w+\["#58;dashboard_mapped<br\/>900 messages waiting"\]/
      assert source =~ "-. monitors .->"
      assert length(Regex.scan(~r/messages waiting/, source)) == 5
    end

    test "has the label over the name, and groups the labeled that run the same" do
      pid = importing(:dashboard_labeled_on_map, 900)

      for number <- 1..2 do
        watcher = labeled(nil, {:watcher, number}, 0)
        :sys.resume(watcher)
        Agent.update(watcher, fn state -> Process.monitor(pid) && state end)
      end

      view = open("/runtime/processes")
      click(view, ".seg button", "Map")
      label = "#123;#58;import_job, 42#125;"
      assert source(view) =~ "#{label}<br/>#40;#58;dashboard_labeled_on_map#41;<br/>900 messages"
      assert source(view) =~ "Map.new/0<br/>2 processes"

      words = "{:import_job, 42} (:dashboard_labeled_on_map) on #{node()}: Monitored by"
      assert has_element?(view, ~s([data-label*="#{words} Map.new/0, 2 processes."]))
    end

    test "counts a caller that couldn't be read" do
      called_from_bare_node(:dashboard_called_on_map)
      view = open("/runtime/processes")
      click(view, ".seg button", "Map")
      assert source(view) =~ "1 process that couldn#39;t be read"
      assert source(view) =~ "-. monitors .-> warn_p0\n"
    end

    test "says when it couldn't read who monitors one" do
      :dashboard_mapped_large |> busy(200) |> watch(@too_many)
      view = open("/runtime/processes")
      click(view, ".seg button", "Map")
      assert source(view) =~ "dashboard_mapped_large"

      assert has_element?(
               view,
               ".notes",
               "Couldn't read who monitors :dashboard_mapped_large on #{node()}."
             )
    end

    test "says why it's empty, and which columns draw it, sorted either way" do
      other = peer(:dashboard_idle)
      view = open("/runtime/processes?node=#{other}")

      for direction <- ["descending", "ascending"] do
        assert has_element?(view, "th[aria-sort=#{direction}]", "Messages waiting")
        click(view, ".seg button", "Map")

        for sentence <- [
              "The map is empty because no process here has messages waiting.",
              "the 5 processes with the most of the column the table is sorted by, now Messages waiting.",
              "To fill the map, sort the table by Memory, Heap (words) or Reductions."
            ],
            do: assert(has_element?(view, "#processes p", sentence))

        refute has_element?(view, "[phx-hook]")
        click(view, ".seg button", "Table")
        click(view, "th button", "Messages waiting")
      end
    end

    test "draws by each column that the empty map names" do
      other = peer(:dashboard_idle_drawn)
      view = open("/runtime/processes?node=#{other}")

      for {column, noun} <- [
            {"Memory", "memory"},
            {"Heap (words)", "heap"},
            {"Reductions", "reductions"}
          ] do
        click(view, "th button", column)
        click(view, ".seg button", "Map")
        assert has_element?(view, "header .meta", "The 5 with the most #{noun}")
        assert has_element?(view, "[phx-hook=RuntimeMap]")
        refute has_element?(view, "#processes p", "The map is empty")
        click(view, ".seg button", "Table")
      end
    end

    test "draws the largest when the table is sorted by memory, least first" do
      view = open("/runtime/processes")
      click(view, "th button", "Memory")
      click(view, ".seg button", "Map")

      assert has_element?(
               view,
               "header .meta",
               "The 5 with the most memory, and who monitors them"
             )

      assert source(view) =~ "MB"
    end
  end
end
