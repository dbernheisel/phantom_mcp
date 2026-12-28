defmodule Phantom.Dashboard.TasksTest do
  # Uses the application's own history, and starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.Dashboard.TaskReader
  alias Phantom.Dashboard.Tasks
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCP
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup do
    History.trim(0)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)
  end

  defp ago(seconds), do: System.system_time(:microsecond) - seconds * 1_000_000

  # Half a unit past each time, so that a slow test doesn't show the next one.
  defp minutes(minutes), do: minutes * 60 + 30

  defp send_task(id, status, seconds_ago, attrs \\ %{}) do
    :ok =
      %{id: id, status: status, sent_at: ago(seconds_ago)}
      |> Map.merge(attrs)
      |> History.record_task()
  end

  defp start_task(id, seconds_ago, name \\ "export_report") do
    send_task(id, :working, seconds_ago, %{name: name, started_at: ago(seconds_ago)})
  end

  defp poll_task(id, status, seconds_ago),
    do: send_task(id, status, seconds_ago, %{asked_at: ago(seconds_ago)})

  defp elicitation(id, seconds_ago, attrs) do
    Map.merge(
      %{
        id: id,
        requested_at: ago(seconds_ago),
        expires_at: ago(seconds_ago - 300),
        resolved_at: nil,
        outcome: nil,
        mode: :form,
        message: "Why is this order being refunded?",
        fields: ["reason", "approval_code"],
        url_host: nil,
        name: "refund_order",
        request_id: 12,
        session_id: "019b4c1e-7a10-7000-8000-0000c3d2907a",
        client_name: "cursor-vscode",
        client_version: "1.0.0",
        protocol_version: "2025-06-18"
      },
      Map.new(attrs)
    )
  end

  defp ask(id, seconds_ago, attrs \\ []),
    do: :ok = id |> elicitation(seconds_ago, attrs) |> History.record_elicitation()

  defp resolve(id, outcome, seconds_ago),
    do: :ok = History.resolve_elicitation(id, %{outcome: outcome, resolved_at: ago(seconds_ago)})

  defp open(path \\ "/runtime/tasks") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  # The page as it is when it's read at `read_at`, whatever the time is now.
  defp render_read_at(read_at) do
    {:ok, %{assigns: assigns}} = Tasks.mount(%Phoenix.LiveView.Socket{})
    {:ok, history} = TaskReader.read(%{"nodes" => ["all"], "sorts" => assigns.sorts}, [])

    render_component(
      &Tasks.render/1,
      Map.merge(assigns, %{
        id: "tasks",
        myself: %Phoenix.LiveComponent.CID{cid: 1},
        picker_target: nil,
        nodes: [to_string(node())],
        selected: "all",
        history: AsyncResult.ok(Map.merge(history, %{read_at: read_at, took_ms: 1}))
      })
    )
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  defp texts(html, selector) when is_binary(html) do
    for node <- html |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        do: node |> LazyHTML.to_tree() |> words() |> Enum.join(" ")
  end

  defp texts(view, selector), do: view |> render() |> texts(selector)

  # Each element's text apart, as LazyHTML.text/1 runs a row's cells together.
  defp words({_tag, _attributes, children}), do: words(children)

  defp words([number, {"span", [{"class", "unit"}], unit} | nodes]) when is_binary(number),
    do: String.split(number <> Enum.join(unit)) ++ words(nodes)

  defp words(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &words/1)
  defp words({:comment, _comment}), do: []
  defp words(text), do: String.split(text)

  defp tasks(view), do: texts(view, "#tasks-tasks tbody tr")
  defp waiting(view), do: texts(view, "#tasks-waiting tbody tr")
  defp ended(view), do: texts(view, "#tasks-ended tbody tr")
  defp states(view), do: texts(view, "#tasks-state button")

  describe "the tasks" do
    test "are listed by the state that was last sent, the ones that need someone first" do
      for {id, status} <- [
            {"completed", :completed},
            {"cancelled", :cancelled},
            {"failed--", :failed},
            {"working-", :working},
            {"needs-in", :input_required},
            {"stuck---", :working}
          ] do
        start_task(id <> "-and-more", minutes(31))
        changed = if id == "stuck---", do: minutes(31), else: minutes(4)
        if id == "working-", do: send_task(id <> "-and-more", :input_required, minutes(5))
        poll_task(id <> "-and-more", status, changed)
        poll_task(id <> "-and-more", status, 6)
      end

      view = open()
      assert has_element?(view, "#tasks header", "6 tasks")

      assert Enum.map(tasks(view), &String.replace(&1, ~r/\d+ s ago$/, "s ago")) == [
               "stuck---… export_report Stuck 31m ago 31m ago s ago",
               "needs-in… export_report Needs input 31m ago 4m ago s ago",
               "working-… export_report Working 31m ago 4m ago s ago",
               "failed--… export_report Failed 31m ago 4m ago s ago",
               "complete… export_report Completed 31m ago 4m ago s ago",
               "cancelle… export_report Cancelled 31m ago 4m ago s ago"
             ]

      assert states(view) == [
               "All 6",
               "Stuck 1",
               "Working 1",
               "Needs input 1",
               "Failed 1",
               "Completed 1",
               "Cancelled 1"
             ]

      assert has_element?(view, "#tasks-tasks td.warn", "Stuck")
      assert has_element?(view, "#tasks", "the one Phantom last sent to a client")
    end

    test "of one state can be picked" do
      start_task("working-1", 60)
      start_task("completed-1", 60)
      poll_task("completed-1", :completed, 30)

      view = open()
      click(view, "#tasks-state button", "Completed")
      assert ["complete… " <> _] = tasks(view)
      assert has_element?(view, "#tasks-state button[aria-pressed=true]", "Completed")

      click(view, "#tasks-state button", "Failed")
      assert tasks(view) == []
      assert has_element?(view, "#tasks", "No task has this state.")
    end

    test "are stuck once they've been working for 10 minutes without a change" do
      start_task("stuck-at-ten-minutes", 600)
      start_task("not-yet-stuck", 590)
      # Needs input can take as long as a person does.
      send_task("waiting-for-long", :input_required, minutes(60))
      # Changed a moment ago, however long it has run.
      send_task("resumed-just-now", :input_required, minutes(60))
      send_task("resumed-just-now", :working, 5)

      assert ["stuck-at… export_report Stuck" <> _, "waiting-… – Needs input" <> _ | working] =
               tasks(open())

      assert [_, _] = working
      assert Enum.all?(working, &(&1 =~ " Working "))
    end

    test "say what this history doesn't have of one that it saw only later" do
      send_task("pushed-only", :completed, 90)
      assert tasks(open()) == ["pushed-o… – Completed – 1m ago –"]
    end

    test "never show a whole ID, which gives access to the task" do
      start_task("whole-id-of-a-task", 1)
      start_task("short-id", 1, "short_one")

      html = render(open())
      assert html =~ "whole-id…"
      refute html =~ "whole-id-of"
      refute html =~ "short-id"
    end

    test "are shown a few at a time, and every one can be reached" do
      for n <- 1..31, do: start_task("task-number-#{n}", n)
      view = open()
      assert length(tasks(view)) == 10
      assert has_element?(view, "#tasks-more-tasks", "Showing 10 of 31.")

      click(view, "#tasks-more-tasks button", "Show more")
      assert length(tasks(view)) == 30
      click(view, "#tasks-more-tasks button", "Show more")
      assert length(tasks(view)) == 31
      refute has_element?(view, "#tasks-more-tasks")
    end
  end

  describe "a question waiting on a client" do
    test "has what it asks, who asked and is asked, and when it gives up, on both protocols" do
      # Near midnight, a time on another day than the read has its date. The year is far off, as
      # a question whose time has run out isn't waiting.
      for {read_at, form_times, stateless_times, url_times} <- [
            {~U[2100-01-01 12:00:00Z], "since 11:58:56 UTC 3m 56s at 12:03:56 UTC",
             "since 11:59:20 UTC 4m 20s at 12:04:20 UTC", "since 11:59:52 UTC Never"},
            {~U[2100-01-01 23:56:00Z], "since 23:54:56 UTC 3m 56s at 23:59:56 UTC",
             "since 23:55:20 UTC 4m 20s at 2100-01-02 00:00:20 UTC", "since 23:55:52 UTC Never"},
            {~U[2100-01-02 00:01:00Z], "since 2100-01-01 23:59:56 UTC 3m 56s at 00:04:56 UTC",
             "since 00:00:20 UTC 4m 20s at 00:05:20 UTC", "since 00:00:52 UTC Never"}
          ] do
        at = fn seconds -> read_at |> DateTime.add(seconds) |> DateTime.to_unix(:microsecond) end

        ask("form", 0, requested_at: at.(-64), expires_at: at.(236))

        ask("stateless", 0,
          requested_at: at.(-40),
          expires_at: at.(260),
          message: "Several customers match. Which one?",
          fields: ["customer"],
          name: "search_orders",
          request_id: "r-1",
          client_name: "acme-support",
          client_version: "2.4.1",
          protocol_version: "2026-07-28"
        )

        ask("url", 0,
          requested_at: at.(-8),
          mode: :url,
          message: "Approve this refund with Acme Pay",
          fields: [],
          url_host: "pay.acme.example",
          expires_at: nil,
          client_name: nil,
          client_version: nil,
          session_id: "short",
          protocol_version: "2025-11-25"
        )

        page = render_read_at(read_at)
        assert [header] = texts(page, "#tasks header")
        assert header =~ "3 questions waiting"

        assert waiting(page) == [
                 "Why is this order being refunded? Form: reason, approval_code refund_order Request 12 cursor-vscode 1.0.0 2025-06-18 …c3d2907a 1m 4s #{form_times}",
                 "Several customers match. Which one? Form: customer search_orders Request r-1 acme-support 2.4.1 2026-07-28 Keeps none 40 s #{stateless_times}",
                 "Approve this refund with Acme Pay Opens a page on pay.acme.example refund_order Request 12 Gave no name 2025-11-25 … 8 s #{url_times}"
               ]

        assert texts(page, "#tasks-ended") == []
      end
    end

    test "is no longer waiting once it's answered or runs out of time" do
      for {id, outcome, waited} <- [
            {"accepted", :accepted, 17},
            {"declined", :declined, 12},
            {"cancelled", :cancelled, 64},
            {"error", :error, 1},
            {"timeout", :timeout, 300}
          ] do
        ask(id, 1_000 + waited)
        resolve(id, outcome, 1_000)
      end

      ask("lapsed", 4_000)

      view = open()
      assert has_element?(view, "#tasks", "No question is waiting on a client.")
      refute has_element?(view, "#tasks-waiting")

      outcomes =
        for row <- ended(view) do
          [_, outcome] = Regex.run(~r/…c3d2907a (.+)$/, row)
          String.replace(outcome, ~r/(\d{4}-\d\d-\d\d )?\d\d:\d\d:\d\d UTC/, "at")
        end

      assert List.last(outcomes) == "Lapsed at –"

      assert Enum.sort(outcomes) == [
               "Answered at 17 s",
               "Cancelled at 1m 4s",
               "Client error at 1 s",
               "Declined at 12 s",
               "Lapsed at –",
               "Timed out at 5m"
             ]

      assert texts(view, "#tasks-ended td.warn") |> Enum.map(&hd(String.split(&1))) == [
               "Timed",
               "Lapsed"
             ]
    end

    test "are shown a few at a time" do
      for n <- 1..11 do
        ask("ended-#{n}", 100 + n)
        resolve("ended-#{n}", :accepted, 100)
        ask("waiting-#{n}", n)
      end

      view = open()
      assert length(waiting(view)) == 10
      assert length(ended(view)) == 10

      click(view, "#tasks-more-ended button", "Show more")
      assert length(ended(view)) == 11
      assert length(waiting(view)) == 10

      click(view, "#tasks-more-waiting button", "Show more")
      assert length(waiting(view)) == 11
    end

    test "cuts a long message, list of fields and request ID short" do
      ask("long", 1,
        message: String.duplicate("m", 10_000),
        fields: for(n <- 1..1_000, do: "field_#{n}"),
        request_id: String.duplicate("r", 10_000)
      )

      assert [row] = waiting(open())
      assert row =~ "mmm…"
      assert byte_size(row) < 1_500
    end
  end

  test "says what it can't show" do
    ask("one", 1)
    view = open()
    limits = view |> texts("#tasks-limits") |> Enum.join()
    assert limits =~ "Answers are never stored."
    assert limits =~ "that a tool asks without waiting for the answer isn't listed"
    assert limits =~ "its node restarted"
    assert limits =~ "can't tell when a client gives up"
  end

  describe "without tasks or questions" do
    test "says that recording is off, and how to turn it on" do
      view = open()
      assert has_element?(view, "#tasks", "Phantom isn't recording calls.")
      assert has_element?(view, "#tasks details", "config :phantom_mcp_dashboard, :history")
      refute has_element?(view, "#tasks table")
    end

    test "says so once recording is on" do
      start_supervised!(Recorder)
      view = open()
      assert has_element?(view, "#tasks", "No tasks yet.")
      assert has_element?(view, "#tasks", "No question is waiting on a client.")
      refute has_element?(view, "#tasks table")
      refute has_element?(view, "#tasks-state")
    end

    test "still shows what was recorded before recording was turned off" do
      start_task("recorded-before", 60)
      view = open()
      assert [_task] = tasks(view)
      assert has_element?(view, "#tasks-history", "isn't recorded now")
    end
  end

  # Working again for 11 minutes, whichever is recorded last.
  test "a task is stuck since it went back to working, also when that's recorded late" do
    start_task("late-state", minutes(25))
    for ago <- [11, 1], do: poll_task("late-state", :working, minutes(ago))
    poll_task("late-state", :input_required, minutes(13))

    assert tasks(open()) == ["late-sta… export_report Stuck 25m ago 11m ago 1m ago"]
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_tasks)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    defp start_dashboard(node) do
      {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      :ok
    end

    defp send_from(node, id, status, seconds_ago, attrs \\ %{}) do
      task = Map.merge(%{id: id, status: status, sent_at: ago(seconds_ago)}, attrs)
      :ok = :erpc.call(node, History, :record_task, [task])
    end

    test "has each task once, with the state that any node sent last", %{other: other} do
      start_dashboard(other)
      start_task("finished-there", minutes(20))
      send_from(other, "finished-there", :completed, minutes(2), %{asked_at: ago(minutes(2))})

      # Both nodes sent that it's working, but it needed input in between.
      start_task("resumed-there", minutes(20))
      send_from(other, "resumed-there", :input_required, minutes(5))
      send_from(other, "resumed-there", :working, minutes(3))
      poll_task("resumed-there", :working, minutes(1))

      # Polled on both, and it never changed.
      start_task("stuck-on-both", minutes(20))
      send_from(other, "stuck-on-both", :working, minutes(12))
      poll_task("stuck-on-both", :working, minutes(1))

      :ok =
        :erpc.call(other, History, :record_elicitation, [elicitation("there", 60, name: "there")])

      view = open()
      assert has_element?(view, "#tasks-nodes option[selected][value=all]")

      assert tasks(view) == [
               "stuck-on… export_report Stuck 20m ago 20m ago 1m ago",
               "resumed-… export_report Working 20m ago 3m ago 1m ago",
               "finished… export_report Completed 20m ago 2m ago 2m ago"
             ]

      assert [question] = waiting(view)
      assert question =~ " there Request 12 "
      refute has_element?(view, "#tasks", "Another node may have sent")
    end

    test "say together when a task went back to working", %{other: other} do
      start_dashboard(other)
      start_task("back-to-work", minutes(25))
      send_from(other, "back-to-work", :input_required, minutes(12))
      poll_task("back-to-work", :working, minutes(1))

      assert tasks(open()) == ["back-to-… export_report Working 25m ago 1m ago 1m ago"]
    end

    test "says that another may know more, with one picked", %{other: other} do
      start_dashboard(other)
      start_task("finished-there", minutes(20))
      send_from(other, "finished-there", :completed, minutes(2))

      view = open("/runtime/tasks?node=#{node()}")
      assert ["finished… export_report Stuck" <> _] = tasks(view)
      assert has_element?(view, "#tasks", "Another node may have sent a newer one.")
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      start_supervised!(Recorder)
      view = open()
      assert has_element?(view, "#tasks [role=alert]", "Partial: #{other}: ")
      assert has_element?(view, "#tasks", "No tasks yet on the nodes that answered.")

      assert has_element?(
               view,
               "#tasks",
               "The nodes that answered have no question waiting on a client."
             )

      start_task("answered-here", 60)
      assert [_task] = tasks(open())

      view = open("/runtime/tasks?node=#{other}")
      assert has_element?(view, "#tasks [role=alert]", to_string(other))
      refute has_element?(view, "#tasks", "No tasks yet")
      refute has_element?(view, "#tasks", "isn't recording")
    end
  end

  describe "from real requests" do
    setup do
      Phantom.Cache.register(MCPRouter)
      start_supervised!(Recorder)
      :ok
    end

    test "a task that its client polls has the state it was told last" do
      :ok = History.record_task(%{id: "completed-by-now", status: :working, sent_at: ago(900)})
      assert ["complete… – Stuck" <> _] = tasks(open())

      MCP.modern("1", "tasks/get", %{"taskId" => "completed-by-now", "name" => "completed-by-now"})

      assert_receive {:conn, _conn}, @timeout
      :sys.get_state(Recorder)

      view = open()
      assert ["complete… – Completed" <> _] = tasks(view)
      refute render(view) =~ "task_s3cret"
    end

    test "neither a redacted field nor the client's answer ever appears" do
      MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "field_s3cret"}))
      assert_receive {:conn, _conn}, @timeout

      session_id = "answers"

      MCP.post(
        "initialize",
        "initialize",
        %{
          "protocolVersion" => "2025-11-25",
          "capabilities" => %{"elicitation" => %{}},
          "clientInfo" => %{"name" => "asker", "version" => "1"}
        },
        session_id: session_id
      )

      assert_receive {:message, %{"id" => "initialize"}}, @timeout
      MCP.post("2", "tools/call", MCP.tool("ask"), session_id: session_id)
      assert_receive {:message, %{"method" => "elicitation/create", "id" => id}}, @timeout
      :sys.get_state(Recorder)

      assert ["Which color? Form: color, count ask Request 2 asker 1 2025-11-25" <> _] =
               waiting(open())

      answer = %{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}
      MCP.send_message(%{"id" => id, "result" => answer}, session_id: session_id)
      assert_receive {:message, %{"id" => "2", "result" => _}}, @timeout
      :sys.get_state(Recorder)

      view = open()
      assert ["Which color? " <> rest] = ended(view)
      assert rest =~ "Answered"
      refute render(view) =~ "s3cret"
    end
  end

  test "works alone in the host's own LiveView, on all nodes until one is picked" do
    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive, session: %{"page" => Phantom.Dashboard.Tasks})

    render_async(view, @timeout)
    refute has_element?(view, "nav")
    assert has_element?(view, "#page-nodes option[selected][value=all]")

    view |> element("#page-nodes") |> render_change(%{"node" => to_string(node())})
    render_async(view, @timeout)
    assert has_element?(view, "#page-nodes option[selected][value='#{node()}']")
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#tasks [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/tasks") |> response(403)
  end
end
