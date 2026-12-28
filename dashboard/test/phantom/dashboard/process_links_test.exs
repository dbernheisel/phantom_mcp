defmodule Phantom.Dashboard.ProcessLinksTest do
  # Where a process's page leads. Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Processes
  alias Phantom.DashboardTest.Busy
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @around "#processes-around"

  defp open(path, conn \\ build_conn()) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, @timeout)
    view
  end

  defp open_process(process, node \\ node()), do: open(path(process, node))

  defp path(process, node \\ node(), at \\ "/runtime") do
    ref = if is_binary(process), do: process, else: inspect(process)
    "#{at}/processes?#{URI.encode_query(node: node, process: ref)}"
  end

  defp follow(view, scope, path) do
    view |> element("#{scope} a[href='#{path}']") |> render_click()
    assert_patch(view, path)
    render_async(view, @timeout)
  end

  defp agent(name \\ nil) do
    opts = if name, do: [name: name], else: []
    start_supervised!(%{id: make_ref(), start: {Agent, :start_link, [fn -> nil end, opts]}})
  end

  defp in_process(pid, fun), do: Agent.update(pid, fn state -> fun.() && state end)

  defp peer(name) do
    {peer, node} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, node) end)
    node
  end

  defp document(view), do: view |> render() |> LazyHTML.from_fragment()
  defp text(html), do: html |> LazyHTML.text() |> String.trim()

  # The cell of a row, by its heading.
  defp cell(view, table, heading) do
    view
    |> document()
    |> LazyHTML.query("#{table} tbody tr")
    |> Enum.find(&(&1 |> LazyHTML.query("th") |> text() == heading))
    |> LazyHTML.query("td")
  end

  # The links in it, as `{path, text}`.
  defp links(view, table, heading) do
    for link <- view |> cell(table, heading) |> LazyHTML.query("a") do
      [path] = LazyHTML.attribute(link, "href")
      {path, text(link)}
    end
  end

  defp source(view) do
    [source] = view |> document() |> LazyHTML.query(".map") |> LazyHTML.attribute("data-source")
    source
  end

  # Where the boxes of the diagram lead.
  defp drawn_links(view),
    do: for([_, path] <- Regex.scan(~r/^click \w+ href "([^"]*)"$/m, source(view)), do: path)

  describe "the group leader" do
    test "links to its process on the same node" do
      leader = agent()
      pid = agent()
      Process.group_leader(pid, leader)
      view = open_process(pid)

      assert [{path, text}] = links(view, ".matrix", "Group leader")
      assert path == path(leader)
      assert text =~ inspect(leader)

      follow(view, ".matrix", path)
      assert has_element?(view, "h1", inspect(leader))
    end

    test "opens without what it leads" do
      leader = agent()
      for _led <- 1..60, do: Process.group_leader(agent(), leader)
      view = open_process(leader)
      assert has_element?(view, "#processes", "Supervised by")
      assert [_supervisor] = drawn_links(view)
    end

    test "on another node links to its process there" do
      other = peer(:dashboard_led)
      {:ok, pid} = :erpc.call(other, Agent, :start, [Map, :new, []])
      leader = Process.group_leader()
      view = open_process(:erpc.call(other, Kernel, :inspect, [pid]), other)

      assert [{path, text}] = links(view, ".matrix", "Group leader")
      assert %{"node" => node, "process" => _process} = URI.decode_query(URI.parse(path).query)
      assert node == to_string(node())
      assert text =~ "on #{node()}"

      follow(view, ".matrix", path)
      assert has_element?(view, ".matrix td.sel", inspect(leader))
      assert has_element?(view, "th[aria-current]", to_string(node()))
    end

    test "on a node that can't be read is text that names the node" do
      {peer, other} = Peer.start_bare(:dashboard_bare_leader)
      on_exit(fn -> Peer.stop(peer, other) end)
      pid = agent()
      leader = :erpc.call(other, :erlang, :whereis, [:user])
      Process.group_leader(pid, leader)
      view = open_process(pid)

      assert links(view, ".matrix", "Group leader") == []

      assert view |> cell(".matrix", "Group leader") |> text() ==
               "#{:erpc.call(other, :erlang, :pid_to_list, [leader]) |> then(&"#PID#{&1}")} on #{other}"
    end
  end

  describe "what's around a process" do
    test "links to each process linked to it, that it monitors, and that monitors it" do
      [pid, linked, monitored, watcher] = for _ <- 1..4, do: agent()
      in_process(pid, fn -> Process.link(linked) end)
      in_process(pid, fn -> Process.monitor(monitored) end)
      in_process(watcher, fn -> Process.monitor(pid) end)
      view = open_process(pid)

      for {heading, other} <- [
            {"Linked to", linked},
            {"Monitors", monitored},
            {"Monitored by", watcher}
          ] do
        assert [{path, text}] = links(view, @around, heading)
        assert path == path(other)
        assert text =~ inspect(other)
        assert path in drawn_links(view)
      end

      follow(view, @around, path(linked))
      assert has_element?(view, "h1", inspect(linked))
      assert [{back, _text}] = links(view, @around, "Linked to")
      assert back == path(pid)
    end

    test "links to who supervises it and what it supervises, by name" do
      child = %{id: :child, start: {Agent, :start_link, [Map, :new, [], [name: :dashboard_led]]}}

      start_supervised!(%{
        id: :top,
        start:
          {Supervisor, :start_link, [[child], [strategy: :one_for_one, name: :dashboard_top]]},
        type: :supervisor
      })

      view = open_process(":dashboard_led")
      assert [{path, ":dashboard_top"}] = links(view, @around, "Supervised by")
      assert path == path(":dashboard_top")
      assert drawn_links(view) == [path]

      follow(view, @around, path)
      assert {path(":dashboard_led"), ":dashboard_led"} in links(view, @around, "Supervises")
    end

    test "links to one that it monitors by name, on the node it named" do
      other = peer(:dashboard_named_monitor)
      Busy.start(:dashboard_far, other, 0)
      agent(:"dashboard near")
      pid = agent()
      in_process(pid, fn -> Process.monitor(:"dashboard near") end)
      in_process(pid, fn -> Process.monitor({:dashboard_far, other}) end)
      view = open_process(pid)

      far = {path(":dashboard_far", other), ":dashboard_far on #{other}"}
      near = {path(~s(:"dashboard near")), ~s(:"dashboard near")}
      assert Enum.sort(links(view, @around, "Monitors")) == Enum.sort([far, near])
      for {path, _text} <- [far, near], do: assert(path in drawn_links(view))

      follow(view, @around, elem(near, 0))
      assert has_element?(view, "h1", ~s(:"dashboard near"))
      refute has_element?(view, "#processes", "isn't running on #{node()}")
    end

    test "links to a process on another node there" do
      other = peer(:dashboard_far_link)
      {:ok, far} = :erpc.call(other, Agent, :start, [Map, :new, []])
      pid = agent()
      in_process(pid, fn -> Process.monitor(far) end)
      view = open_process(pid)

      local = :erpc.call(other, Kernel, :inspect, [far])
      assert [{path, text}] = links(view, @around, "Monitors")
      assert path == path(local, other)
      assert text =~ "#{local} on #{other}"

      follow(view, @around, path)
      assert has_element?(view, "h1", local)
      assert has_element?(view, ".matrix thead", to_string(other))
    end

    test "links to one on another node that has the same pid there as its supervisor here" do
      [here, there] = [peer(:dashboard_twin_here), peer(:dashboard_twin_there)]

      # Pids are given in order, so these have every number that the supervisor's can be.
      for _ <- 1..500, do: Node.spawn(here, Process, :sleep, [:infinity])
      options = [[], [strategy: :one_for_one]]
      {:ok, holder} = :erpc.call(here, Agent, :start, [Supervisor, :start_link, options])
      {:ok, supervisor} = Agent.get(holder, Function, :identity, [])
      twins = for _ <- 1..2_000, do: Node.spawn(there, Process, :sleep, [:infinity])
      own = fn pid -> String.replace(inspect(pid), ~r/<\d+/, "<0") end
      twin = Enum.find(twins, &(own.(&1) == own.(supervisor)))

      # By name, it's read on its own node, which writes its pid as this one writes its own.
      true = :erpc.call(there, Process, :register, [twin, :dashboard_twin])
      start = {Agent, :start_link, [Process, :monitor, [{:dashboard_twin, there}]]}
      {:ok, pid} = Supervisor.start_child(supervisor, %{id: :child, start: start})
      view = open_process(own.(pid), here)

      assert [{above, _text}] = links(view, @around, "Supervised by")
      assert above == path(own.(supervisor), here)
      assert [{path, _text}] = links(view, @around, "Monitors")
      assert path == path(":dashboard_twin", there)
      assert path in drawn_links(view)
      refute has_element?(view, "#{@around} th", "Linked to")
    end

    test "names the node of one that couldn't be read, without a link" do
      {peer, other} = Peer.start_bare(:dashboard_bare_around)
      on_exit(fn -> Peer.stop(peer, other) end)
      pid = agent()
      far = :erpc.call(other, :erlang, :whereis, [:user])
      in_process(pid, fn -> Process.monitor(far) end)
      in_process(pid, fn -> Process.monitor({:kernel_sup, other}) end)
      view = open_process(pid)

      assert links(view, @around, "Monitors") == []

      assert view |> cell(@around, "Monitors") |> text() =~
               ~r/^#PID<0\.\d+\.0> on #{other}, :kernel_sup on #{other}$/

      refute Enum.any?(drawn_links(view), &(&1 =~ URI.encode_www_form(to_string(other))))
      assert source(view) =~ "1 process that couldn#39;t be read"
    end

    test "links a port to its page" do
      pid = agent()
      cat = {:spawn_executable, System.find_executable("cat")}
      in_process(pid, fn -> Port.open(cat, [:binary]) end)
      {:links, linked} = Process.info(pid, :links)
      [port] = Enum.filter(linked, &is_port/1)
      view = open_process(pid)

      path = "/runtime/ports?#{URI.encode_query(node: node(), port: inspect(port))}"
      assert {path, inspect(port)} in links(view, @around, "Linked to")
      assert path in drawn_links(view)

      view |> element("#{@around} a[href='#{path}']") |> render_click()
      assert_patch(view, path)
      render_async(view, @timeout)
      assert has_element?(view, "#ports h1", inspect(port))
    end

    test "links a port that it monitors by name to the port's page" do
      pid = agent()
      cat = {:spawn_executable, System.find_executable("cat")}

      in_process(pid, fn ->
        cat |> Port.open([:binary]) |> Process.register(:dashboard_named_port)
        :erlang.monitor(:port, :dashboard_named_port)
      end)

      port = inspect(Process.whereis(:dashboard_named_port))
      view = open_process(pid)
      path = "/runtime/ports?#{URI.encode_query(node: node(), port: port)}"
      assert links(view, @around, "Monitors") == [{path, port}]
      assert path in drawn_links(view)
    end

    test "has one that it monitors by its pid and by its name once" do
      [pid, other] = [agent(), agent(:dashboard_twice)]
      in_process(pid, fn -> Process.monitor(other) end)
      in_process(pid, fn -> Process.monitor(:dashboard_twice) end)
      view = open_process(pid)

      path = path(":dashboard_twice")
      assert links(view, @around, "Monitors") == [{path, ":dashboard_twice"}]
      assert path in drawn_links(view)
    end

    test "lists and draws each of several that run the same" do
      pid = agent()
      watchers = for _ <- 1..3, do: Busy.watch(pid)
      on_exit(fn -> Enum.each(watchers, &Busy.kill/1) end)
      view = open_process(pid)

      paths = for {path, _text} <- links(view, @around, "Monitored by"), do: path
      assert Enum.sort(paths) == watchers |> Enum.map(&path/1) |> Enum.sort()
      for path <- paths, do: assert(path in drawn_links(view))
    end

    test "has the label of one first, on this node and on another" do
      other = peer(:dashboard_labeled_around)
      {:ok, away} = :erpc.call(other, Agent, :start, [Map, :new, []])
      pid = agent()
      here = agent()
      named = agent(:dashboard_labeled_link)

      for labeled <- [here, named, away] do
        :ok = Agent.update(labeled, Busy, :label, [{:import_job, 42}])
        in_process(pid, fn -> Process.monitor(labeled) end)
      end

      view = open_process(pid)
      local = :erpc.call(other, Kernel, :inspect, [away])

      assert view |> links(@around, "Monitors") |> Enum.sort() ==
               Enum.sort([
                 {path(here), "{:import_job, 42} (#{inspect(here)})"},
                 {path(":dashboard_labeled_link"), "{:import_job, 42} (:dashboard_labeled_link)"},
                 {path(local, other), "{:import_job, 42} (#{local}) on #{other}"}
               ])

      label = "#123;#58;import_job, 42#125;"
      assert source(view) =~ "#{label}<br/>#40;#58;dashboard_labeled_link#41;"
      assert has_element?(view, "[data-label*='{:import_job, 42} (:dashboard_labeled_link)']")
    end

    test "lists the first 250 of a kind, and how many more there are" do
      pid = agent()
      watchers = for _ <- 1..260, do: Busy.watch(pid)
      on_exit(fn -> Enum.each(watchers, &Busy.kill/1) end)
      view = open_process(pid)

      assert length(links(view, @around, "Monitored by")) == 250
      assert view |> cell(@around, "Monitored by") |> text() =~ ~r/and 10 more$/
    end

    test "says so when there's nothing" do
      {:ok, pid} = Agent.start(fn -> nil end)
      on_exit(fn -> Busy.kill(pid) end)
      view = open_process(pid)
      assert has_element?(view, "#processes p", "Nothing is linked to it")
      refute has_element?(view, @around)
    end
  end

  describe "a link" do
    test "to a process that has exited says so" do
      [pid, watched] = for _ <- 1..2, do: agent()
      in_process(pid, fn -> Process.monitor(watched) end)
      view = open_process(pid)
      Busy.kill(watched)

      follow(view, @around, path(watched))
      assert has_element?(view, "h1", inspect(watched))
      assert has_element?(view, "#processes p", "isn't running on #{node()}")
      refute has_element?(view, "[role=alert]")
    end

    test "keeps the node and the order picked, and Back returns" do
      other = peer(:dashboard_kept)
      Busy.start(:dashboard_kept, other, 0)
      view = open("/runtime/processes?node=#{other}")
      view |> element("th button", "Memory") |> render_click()
      render_async(view, @timeout)

      from = path(":dashboard_kept", other)
      render_patch(view, from)
      render_async(view, @timeout)
      [{supervisor, _text} | _] = links(view, ".matrix", "Group leader")
      follow(view, ".matrix", supervisor)

      # As the browser's Back does.
      render_patch(view, from)
      render_async(view, @timeout)
      assert has_element?(view, "h1", ":dashboard_kept")
      assert has_element?(view, "th[aria-current]", to_string(other))

      view |> element("header button", "All processes") |> render_click()
      assert_patch(view, "/runtime/processes?#{URI.encode_query(node: other)}")
      render_async(view, @timeout)
      assert has_element?(view, "th[aria-sort=ascending]", "Memory")
    end

    test "to a port keeps the order picked for when the reader comes back" do
      agent = agent()
      cat = {:spawn_executable, System.find_executable("cat")}
      in_process(agent, fn -> Port.open(cat, [:binary]) end)
      view = open("/runtime/processes")
      view |> element("th button", "Memory") |> render_click()
      render_async(view, @timeout)
      render_patch(view, path(agent))
      render_async(view, @timeout)

      [port] =
        for {"/runtime/ports" <> _ = path, _} <- links(view, @around, "Linked to"), do: path

      follow(view, @around, port)
      render_patch(view, path(agent))
      render_async(view, @timeout)
      view |> element("header button", "All processes") |> render_click()
      render_async(view, @timeout)
      assert has_element?(view, "th[aria-sort=ascending]", "Memory")
      assert has_element?(view, "header .meta", "least memory first")
    end

    test "leaves the order picked last, when the dashboard still has an earlier one" do
      other = peer(:dashboard_sorted)
      view = open("/runtime/processes")
      view |> element("th button", "Memory") |> render_click()

      # As when a node is picked before the dashboard has read which order was picked.
      send(view.pid, {:runtime_process_order, {"reductions", :desc}})
      view |> element("#processes-nodes") |> render_change(%{"node" => to_string(other)})
      render_async(view, @timeout)

      assert has_element?(view, "#processes-nodes option[selected]", to_string(other))
      assert has_element?(view, "th[aria-sort=ascending]", "Memory")
    end

    test "works by keyboard and says where it goes" do
      [pid, linked] = for _ <- 1..2, do: agent()
      in_process(pid, fn -> Process.link(linked) end)
      view = open_process(pid)

      links = view |> document() |> LazyHTML.query("#{@around} a, .matrix a")
      assert Enum.count(links) >= 3

      for link <- links do
        assert ["/runtime/processes?" <> _] = LazyHTML.attribute(link, "href")
        assert LazyHTML.attribute(link, "tabindex") == []
        assert text(link) =~ ~r/#PID<|^:|^[A-Z]/
      end

      # An image has nothing in it to go to.
      assert has_element?(view, ".map > [role=group]")
      refute has_element?(view, ".map [role=img]")
    end

    test "is behind the host's auth" do
      pid = agent()
      path = path(pid, node(), "/staff/runtime")
      assert build_conn() |> get(path) |> response(403)

      view = open(path, init_test_session(build_conn(), %{"staff" => "yes"}))
      assert [{"/staff/runtime/processes?" <> _, _text}] = links(view, @around, "Supervised by")
    end

    test "changes nothing in what it opens" do
      [pid, linked] = for _ <- 1..2, do: agent()
      in_process(pid, fn -> Process.link(linked) end)
      items = [:links, :monitors, :monitored_by, :group_leader, :message_queue_len, :status]
      before = Process.info(linked, items)

      pid |> open_process() |> follow(@around, path(linked))
      assert Process.info(linked, items) == before
    end

    test "is only its text in the host's own LiveView" do
      agent(:dashboard_embedded_links)
      session = %{"page" => Processes}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      render_async(view, @timeout)
      view |> element("th button", "Memory") |> render_click()
      render_async(view, @timeout)
      view |> element("tbody tr:nth-child(1) button") |> render_click()
      render_async(view, @timeout)

      assert view |> cell(".matrix", "Group leader") |> text() =~ "#PID<"
      refute has_element?(view, "#page a")
    end
  end
end
