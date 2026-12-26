defmodule Phantom.Dashboard.HistorySortTest do
  # The pages on the history, sorted by their readers before the cut. Uses the application's
  # own history and sessions, and starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.A2AReader
  alias Phantom.Dashboard.AuthFailuresReader
  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.SessionReader
  alias Phantom.Dashboard.SessionTraceReader
  alias Phantom.Dashboard.TaskReader
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Sessions

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @session "019b4c1e-7a10-7000-8000-000018ec759d"

  setup do
    clear()
    on_exit(&clear/0)
    %{now: System.system_time(:microsecond)}
  end

  defp clear do
    Application.delete_env(:phantom_mcp_dashboard, :history)
    History.trim(0)
    Sessions.clear()
  end

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
    view
  end

  defp pick_node(view, page, node) do
    view |> element("##{page}-nodes") |> render_change(%{"node" => to_string(node)})
    render_async(view, @timeout)
    view
  end

  defp sort(view, table, title), do: click(view, "##{table} th button", exactly(title))
  defp exactly(title), do: ~r/^\s*#{Regex.escape(title)}\s*$/

  defp cells(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  defp marked(view, table) do
    for th <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("##{table} th"),
        [direction] <- [LazyHTML.attribute(th, "aria-sort")],
        do: {th |> LazyHTML.text() |> String.trim(), direction}
  end

  # The names of the first `shown` of `seeds`, which are in the order the table opens with:
  # those with the same value stay in it, and those without one are last either way.
  defp first(seeds, value, direction, shown) do
    {without, with_value} = Enum.split_with(seeds, &is_nil(value.(&1)))

    (Enum.sort_by(with_value, value, direction) ++ without)
    |> Enum.take(shown)
    |> Enum.map(& &1.id)
  end

  # Clicks each header twice. `selector` is of the cells that have a seed's `id`.
  defp assert_sorts(view, table, selector, seeds, shown, columns) do
    for {title, value} <- columns, {direction, said} <- [asc: "ascending", desc: "descending"] do
      sort(view, table, title)
      assert marked(view, table) == [{title, said}]

      assert {title, direction, cells(view, "##{table} #{selector}")} ==
               {title, direction, first(seeds, value, direction, shown)}
    end
  end

  # In an order that no column has.
  defp shuffled(numbers), do: Enum.sort_by(numbers, &rem(&1 * 37, 101))

  defp start_history(node) do
    {:ok, _apps} = :erpc.call(node, Application, :ensure_all_started, [:phantom_mcp_dashboard])
    :ok
  end

  defp start_peer(name) do
    {peer, other} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, other) end)
    start_history(other)
    other
  end

  defp call(attrs) do
    Map.merge(
      %{
        method: "tools/call",
        name: "refund_order",
        duration_us: 1_000,
        outcome: :ok,
        error_code: nil,
        session_id: @session,
        client_name: "acme-support",
        client_version: "2.3.0",
        protocol_version: "2025-11-25",
        trace_id: "0af7651916cd43dd8448eb211c80319c",
        trace_origin: :client
      },
      Map.new(attrs)
    )
  end

  defp record(entry), do: :ok = History.record(entry)
  defp record_on(node, entry), do: :ok = :erpc.call(node, History, :record, [entry])

  describe "Calls" do
    @outcomes %{0 => :ok, 1 => :jsonrpc_error, 2 => :tool_error, 3 => :exception}

    # 104 tools, of which the page shows 100.
    defp seed_tools(now) do
      once =
        for n <- shuffled(1..101) do
          outcome = @outcomes[rem(n, 4)]
          at = now - n * 1_000_000
          took = rem(n * 53, 101) * 1_000 + 500
          id = "tool_#{String.pad_leading("#{n}", 3, "0")}"
          record(call(at: at, name: id, outcome: outcome, duration_us: took))
          tool(id, [outcome], [took], if(outcome != :ok, do: at))
        end

      often =
        for {id, failed, outcome, slowest} <- [
              {"often_a", 10, :tool_error, 200_000},
              {"often_b", 20, :jsonrpc_error, 400_000}
            ] do
          at = now - 500_000_000
          outcomes = List.duplicate(outcome, failed) ++ List.duplicate(:ok, 100 - failed)
          took = for n <- 1..100, do: slowest + n * 1_000

          for {outcome, us} <- Enum.zip(outcomes, took),
              do: record(call(at: at, name: id, outcome: outcome, duration_us: us))

          tool(id, outcomes, took, at)
        end

      # Not answered yet, so it has no share that failed.
      record(call(at: now, name: "asked", outcome: :input_required, duration_us: 700))

      Enum.sort_by(
        [tool("asked", [:input_required], [700], nil) | once ++ often],
        &{-&1.rate, -&1.calls, &1.id}
      )
    end

    defp tool(id, outcomes, took, last_failure) do
      calls = length(outcomes)
      failed = Enum.frequencies(outcomes)
      took = Enum.sort(took)
      at_least = fn enough, nth -> if calls >= enough, do: Enum.at(took, nth - 1) end

      %{
        id: id,
        calls: calls,
        failed: failed,
        rate: Enum.count(outcomes, &(&1 not in [:ok, :input_required])) / calls,
        p50: at_least.(1, ceil(calls / 2)),
        p95: at_least.(20, 95),
        p99: at_least.(100, 99),
        last_failure: last_failure
      }
    end

    test "sorts by each column before it cuts to 100, and opens with the most failed", %{now: now} do
      seeds = seed_tools(now)
      view = open("/runtime/calls")
      names = "td:first-child code"

      assert marked(view, "calls-by-name") == [{"Failed", "descending"}]
      assert cells(view, "#calls-by-name #{names}") == first(seeds, & &1.rate, :desc, 100)

      assert_sorts(view, "calls-by-name", names, seeds, 100, [
        {"Call", & &1.id},
        {"Calls", & &1.calls},
        {"Failed", & &1.rate},
        {"Protocol", & &1.failed[:jsonrpc_error]},
        {"Tool", & &1.failed[:tool_error]},
        {"Exception", & &1.failed[:exception]},
        {"p50", & &1.p50},
        {"p95", & &1.p95},
        {"p99", & &1.p99},
        {"Last error, UTC", & &1.last_failure}
      ])
    end

    test "starts a sort at the first page, and keeps it on Refresh", %{now: now} do
      seeds = seed_tools(now)
      view = open("/runtime/calls")
      click(view, "#calls-rows button", "Next")
      assert has_element?(view, "#calls-rows", "Showing 101–104 of 104")

      sort(view, "calls-by-name", "p50")
      assert has_element?(view, "#calls-rows", "Showing 1–100 of 104")

      click(view, "#calls button", "Refresh")
      assert marked(view, "calls-by-name") == [{"p50", "ascending"}]

      assert cells(view, "#calls-by-name td:first-child code") ==
               first(seeds, & &1.p50, :asc, 100)
    end

    # 12 failures, of which the page shows 5.
    defp seed_failures(now) do
      kinds = [
        {:exception, [error_class: "MyApp.Timeout"], {"MyApp.Timeout", 0}},
        {:exception, [error_class: "MyApp.Gone"], {"MyApp.Gone", 0}},
        {:exception, [], nil},
        {:tool_error, [response_size: 900], {"The tool answered with an error", 900}},
        {:tool_error, [response_size: 1_200], {"The tool answered with an error", 1_200}},
        {:jsonrpc_error, [error_code: -32602], {"-32602 Invalid params", 0}},
        {:jsonrpc_error, [error_code: -32603], {"-32603 Internal error", 0}}
      ]

      for {n, index} <- Enum.with_index(shuffled(1..12)) do
        {outcome, attrs, what} = Enum.at(kinds, rem(n, length(kinds)))
        at = now - index * 1_000_000
        id = "failed_#{String.pad_leading("#{n}", 2, "0")}"
        record(call([at: at, name: id, outcome: outcome] ++ attrs))
        %{id: id, at: at, outcome: outcome, what: what}
      end
    end

    test "sorts the failures by each column before each node cuts them", %{now: now} do
      seeds = seed_failures(now)
      view = open("/runtime/calls")
      assert marked(view, "calls-failures") == [{"Time, UTC", "descending"}]
      assert cells(view, "#calls-failures td:nth-child(3)") == first(seeds, & &1.at, :desc, 5)

      assert_sorts(view, "calls-failures", "td:nth-child(3)", seeds, 5, [
        {"Time, UTC", & &1.at},
        {"Failed by", & &1.outcome},
        {"Call", & &1.id},
        {"What happened", & &1.what}
      ])

      # The other table has its own.
      assert marked(view, "calls-by-name") == [{"Failed", "descending"}]

      click(view, "#calls button", "Show more")
      assert marked(view, "calls-failures") == [{"What happened", "descending"}]
      assert length(cells(view, "#calls-failures td:nth-child(3)")) == 12
    end

    test "keeps the failures' sort on another node, where only one has no Node column", %{
      now: now
    } do
      other = start_peer(:dashboard_sort_calls)
      # The slow sort wants both nodes' first ones, whichever failed last.
      for n <- 1..6, do: record(call(at: now - n, name: "here_#{n}", outcome: :tool_error))

      for n <- 1..6,
          do:
            record_on(
              other,
              call(at: now - 1_000 - n, name: "a_there_#{n}", outcome: :tool_error)
            )

      view = open("/runtime/calls?node=all")
      sort(view, "calls-failures", "Call")

      assert cells(view, "#calls-failures td:nth-child(3)") ==
               for(n <- 1..5, do: "a_there_#{n}")

      pick_node(view, "calls", node())
      assert marked(view, "calls-failures") == [{"Call", "ascending"}]
      assert cells(view, "#calls-failures td:nth-child(3)") == for(n <- 1..5, do: "here_#{n}")

      pick_node(view, "calls", "all")

      for direction <- [:asc, :desc] do
        sort(view, "calls-failures", "Node")
        [first | _] = Enum.sort([to_string(node()), to_string(other)], direction)
        assert cells(view, "#calls-failures td:nth-child(5)") == List.duplicate(first, 5)
      end

      pick_node(view, "calls", node())
      assert marked(view, "calls-failures") == [{"Time, UTC", "descending"}]
      pick_node(view, "calls", "all")
      assert marked(view, "calls-failures") == [{"Node", "descending"}]
    end
  end

  describe "Tasks" do
    @ranks %{working: 2, input_required: 1, failed: 3, completed: 4, cancelled: 5}
    @statuses Map.keys(@ranks)

    # 23 tasks, of which the page shows 10.
    defp seed_tasks(now) do
      seconds = fn seconds -> now - seconds * 1_000_000 end

      for n <- shuffled(1..23) do
        status = Enum.at(@statuses, rem(n, 5))
        id = "#{String.pad_leading("#{n}", 2, "0")}-task--and-more"
        name = if rem(n, 6) != 0, do: "tool_#{rem(n * 7, 23)}"
        changed_at = seconds.(rem(n * 11, 23) + 60)
        started_at = if rem(n, 7) != 0, do: seconds.(rem(n * 5, 23) + 300)
        asked_at = if rem(n, 4) != 0, do: seconds.(rem(n * 3, 23) + 5)

        :ok =
          History.record_task(%{
            id: id,
            status: status,
            sent_at: changed_at,
            name: name,
            started_at: started_at,
            asked_at: asked_at
          })

        %{
          id: String.slice(id, 0, 8) <> "…",
          name: name,
          rank: @ranks[status],
          status: status,
          started_at: started_at,
          changed_at: changed_at,
          asked_at: asked_at
        }
      end
      |> Enum.sort_by(&{&1.rank, -&1.changed_at})
    end

    test "sorts the tasks by each column before it cuts, and opens by who needs someone", %{
      now: now
    } do
      seeds = seed_tasks(now)
      view = open("/runtime/tasks")
      assert marked(view, "tasks-tasks") == [{"State", "ascending"}]

      assert cells(view, "#tasks-tasks td:first-child") ==
               seeds |> Enum.take(10) |> Enum.map(& &1.id)

      assert_sorts(view, "tasks-tasks", "td:first-child", seeds, 10, [
        {"Task", & &1.id},
        {"Tool", & &1.name},
        {"Started", & &1.started_at},
        {"Last change", & &1.changed_at},
        {"Last asked about", & &1.asked_at}
      ])

      # From the ones that are done, and back.
      sort(view, "tasks-tasks", "State")

      assert cells(view, "#tasks-tasks td:first-child") ==
               seeds |> Enum.take(10) |> Enum.map(& &1.id)

      sort(view, "tasks-tasks", "State")
      assert cells(view, "#tasks-tasks td:first-child") == first(seeds, & &1.rank, :desc, 10)

      # One state's are in the same order.
      sort(view, "tasks-tasks", "Tool")
      click(view, "#tasks-state button", "Completed")

      assert cells(view, "#tasks-tasks td:first-child") ==
               seeds |> Enum.filter(&(&1.status == :completed)) |> first(& &1.name, :asc, 10)
    end

    # 14 questions, of which the page shows 10.
    defp seed_questions(now, resolved) do
      for n <- shuffled(1..14) do
        requested_at = now - (n + 400) * 1_000_000
        name = if rem(n, 5) != 0, do: "tool_#{rem(n * 3, 14)}"
        client = if rem(n, 6) != 0, do: "client_#{rem(n * 9, 14)}"
        session = "019b4c1e-7a10-7000-8000-0000c3d2#{String.pad_leading("#{n * 71}", 4, "0")}"
        protocol = if rem(n, 4) == 0, do: "2026-07-28", else: "2025-06-18"
        expires_at = if rem(n, 3) != 0, do: now + rem(n * 5, 14) * 60_000_000 + 60_000_000

        question = %{
          id: "question-#{n}",
          requested_at: requested_at,
          expires_at: expires_at,
          resolved_at: nil,
          outcome: nil,
          mode: :url,
          message: "Question #{String.pad_leading("#{n}", 2, "0")}?",
          fields: nil,
          url_host: nil,
          name: name,
          request_id: "",
          session_id: session,
          client_name: client,
          client_version: "1",
          protocol_version: protocol
        }

        :ok = History.record_elicitation(question)
        ended = if resolved, do: resolve_question(question, n, now)

        %{
          id: question.message <> "Opens a page",
          name: name,
          client: client,
          session: if(protocol != "2026-07-28", do: String.slice(session, -8, 8)),
          waiting: now - requested_at,
          expires_at: expires_at,
          outcome: ended && ended.text,
          ended_at: ended && ended.at,
          waited: ended && ended.at - requested_at
        }
      end
    end

    defp resolve_question(question, n, now) do
      {outcome, text} =
        Enum.at(
          [
            accepted: "Answered",
            declined: "Declined",
            cancelled: "Cancelled",
            error: "Client error",
            timeout: "Timed out"
          ],
          rem(n, 5)
        )

      at = now - (rem(n * 11, 14) + 1) * 1_000_000
      :ok = History.resolve_elicitation(question.id, %{outcome: outcome, resolved_at: at})
      %{text: text, at: at}
    end

    @asked [
      {"Question", :id},
      {"Asked by", :name},
      {"Client", :client},
      {"Session", :session}
    ]
    defp asked_columns, do: for({title, key} <- @asked, do: {title, & &1[key]})

    test "sorts the questions that wait, which open with the longest wait", %{now: now} do
      seeds = now |> seed_questions(false) |> Enum.sort_by(& &1.waiting, :desc)
      view = open("/runtime/tasks")
      assert marked(view, "tasks-waiting") == [{"Waiting", "descending"}]
      assert cells(view, "#tasks-waiting td:first-child") == first(seeds, & &1.waiting, :desc, 10)

      columns = [{"Waiting", & &1.waiting}, {"Gives up in", & &1.expires_at} | asked_columns()]
      assert_sorts(view, "tasks-waiting", "td:first-child", seeds, 10, columns)
    end

    test "sorts the questions that no longer wait, which open with the last to end", %{now: now} do
      seeds = now |> seed_questions(true) |> Enum.sort_by(& &1.ended_at, :desc)
      view = open("/runtime/tasks")
      assert marked(view, "tasks-ended") == [{"Ended", "descending"}]
      assert cells(view, "#tasks-ended td:first-child") == first(seeds, & &1.ended_at, :desc, 10)

      columns = [
        {"Outcome", & &1.outcome},
        {"Ended", & &1.ended_at},
        {"Waited", & &1.waited} | asked_columns()
      ]

      assert_sorts(view, "tasks-ended", "td:first-child", seeds, 10, columns)
    end

    test "keeps each table's sort on Refresh and another node", %{now: now} do
      other = start_peer(:dashboard_sort_tasks)
      seeds = seed_tasks(now)
      seed_questions(now, false)
      view = open("/runtime/tasks")
      sort(view, "tasks-tasks", "Tool")
      sort(view, "tasks-waiting", "Client")
      sorted = first(seeds, & &1.name, :asc, 10)

      for change <- [
            &click(&1, "#tasks button", "Refresh"),
            &pick_node(&1, "tasks", other),
            &pick_node(&1, "tasks", node())
          ],
          do: change.(view)

      assert marked(view, "tasks-tasks") == [{"Tool", "ascending"}]
      assert marked(view, "tasks-waiting") == [{"Client", "ascending"}]
      assert cells(view, "#tasks-tasks td:first-child") == sorted
    end
  end

  describe "A2A" do
    # 13 agents and 26 rows, of which the page shows 10.
    defp seed_requests(now) do
      rows =
        for n <- shuffled(1..13),
            {method, calls} <- [{"SendMessage", rem(n, 4) + 1}, {"Get", 1}] do
          agent = "agent_#{String.pad_leading("#{n}", 2, "0")}"
          failed = if method == "Get" and rem(n, 3) == 0, do: 1, else: 0
          took = rem(n * 7, 13) * 1_000 + if(method == "Get", do: 500, else: 100)

          for call <- 1..calls do
            record(%{
              at: now,
              method: method,
              name: agent,
              agent_id: agent,
              duration_us: took,
              outcome: if(call <= failed, do: :jsonrpc_error, else: :ok),
              error_code: nil
            })
          end

          %{agent: agent, method: method, id: "#{agent} #{method}", requests: calls}
          |> Map.merge(%{rate: failed / calls, p50: took})
        end

      of_agent = Enum.group_by(rows, & &1.agent, & &1.requests)

      Enum.sort_by(rows, &{-Enum.sum(of_agent[&1.agent]), &1.agent, -&1.requests, &1.method})
    end

    defp requests(view) do
      Enum.zip_with(
        cells(view, "#a2a-requests td:nth-child(1)"),
        cells(view, "#a2a-requests td:nth-child(2)"),
        &"#{&1} #{&2}"
      )
    end

    test "sorts the requests by each column, and opens with the busiest agent", %{now: now} do
      seeds = seed_requests(now)
      view = open("/runtime/a2a")

      # Which no column has.
      assert marked(view, "a2a-requests") == []
      assert has_element?(view, "#a2a-requests-order", "The agent with the most requests first.")
      assert requests(view) == seeds |> Enum.take(10) |> Enum.map(& &1.id)

      for {title, value} <- [
            {"Agent", & &1.agent},
            {"Method", & &1.method},
            {"Requests", & &1.requests},
            {"Failed", & &1.rate},
            {"p50", & &1.p50},
            {"p95", fn _row -> nil end},
            {"p99", fn _row -> nil end}
          ],
          {direction, said} <- [asc: "ascending", desc: "descending"] do
        sort(view, "a2a-requests", title)
        assert marked(view, "a2a-requests") == [{title, said}]

        assert {title, direction, requests(view)} ==
                 {title, direction, first(seeds, value, direction, 10)}
      end

      refute has_element?(view, "#a2a-requests-order")
    end

    # 14 webhooks, and a failed push to each, of which the page shows 10.
    defp seed_pushes(now) do
      for {n, index} <- Enum.with_index(shuffled(1..14)) do
        host = "host-#{String.pad_leading("#{n}", 2, "0")}.example"
        at = now - (index + 1) * 1_000_000
        delivered = rem(n, 3)
        dropped = rem(n, 4)
        tries = rem(n, 5) + 1
        update = Enum.at([:status, :artifact, :task, :message, nil], rem(n, 5))

        {answer, last} =
          Enum.at(
            [
              {"404", [error_code: 404]},
              {"503", [error_code: 503]},
              {"Timed out", [error_class: "timeout"]},
              {"econnreset", [error_class: "econnreset"]},
              {nil, []}
            ],
            rem(n, 5)
          )

        push = fn attrs ->
          record(
            Map.merge(
              %{
                at: at,
                method: "a2a/push",
                name: host,
                task_id: "t-#{String.pad_leading("#{rem(n * 5, 14)}", 6, "0")}-and-more",
                config_id: "c1",
                update: update,
                duration_us: 5_000,
                attempt: 1,
                retries_left: 0,
                outcome: :ok,
                error_code: nil,
                error_class: nil
              },
              Map.new(attrs)
            )
          )
        end

        for m <- 1..delivered//1, do: push.(at: at - 100_000_000 - m)

        for _ <- 1..dropped//1,
            do: push.(outcome: :dropped, attempt: nil, retries_left: nil)

        failed = [outcome: :delivery_failed] ++ last

        for try <- 1..tries,
            do: push.([at: at - tries + try, attempt: try, retries_left: tries - try] ++ failed)

        %{
          id: host,
          updates: delivered + dropped + 1,
          delivered: delivered,
          gave_up: 1,
          dropped: dropped,
          lost: dropped + 1,
          retries: tries - 1,
          last_delivered_at: if(delivered > 0, do: at - 100_000_001),
          at: at,
          task: rem(n * 5, 14),
          update: update && to_string(update),
          answer: answer,
          tries: tries
        }
      end
    end

    test "sorts the webhooks by each column, and opens with the most lost", %{now: now} do
      seeds = now |> seed_pushes() |> Enum.sort_by(&{-&1.lost, -&1.updates, &1.id})
      view = open("/runtime/a2a")
      assert marked(view, "a2a-webhooks") == [{"Lost", "descending"}]
      assert cells(view, "#a2a-webhooks td:first-child") == first(seeds, & &1.lost, :desc, 10)

      assert_sorts(view, "a2a-webhooks", "td:first-child", seeds, 10, [
        {"Webhook", & &1.id},
        {"Updates", & &1.updates},
        {"Delivered", & &1.delivered},
        {"Lost", & &1.lost},
        {"Gave up", & &1.gave_up},
        {"Dropped", & &1.dropped},
        {"Retries", & &1.retries},
        {"Last delivered", & &1.last_delivered_at}
      ])
    end

    test "sorts the failed pushes by each column, and opens with the last tried", %{now: now} do
      seeds = seed_pushes(now)
      view = open("/runtime/a2a")
      assert marked(view, "a2a-failures") == [{"Last try, UTC", "descending"}]
      assert cells(view, "#a2a-failures td:nth-child(2)") == first(seeds, & &1.at, :desc, 10)

      assert_sorts(view, "a2a-failures", "td:nth-child(2)", seeds, 10, [
        {"Last try, UTC", & &1.at},
        {"Webhook", & &1.id},
        {"Task", & &1.task},
        {"Update", & &1.update},
        {"Answer", & &1.answer},
        {"Outcome", & &1.tries}
      ])
    end

    test "keeps each table's sort on Refresh and another node", %{now: now} do
      other = start_peer(:dashboard_sort_a2a)
      seeds = seed_requests(now)
      seed_pushes(now)
      view = open("/runtime/a2a")
      sort(view, "a2a-requests", "p50")
      sort(view, "a2a-webhooks", "Webhook")
      click(view, "#a2a button", "Refresh")
      pick_node(view, "a2a", other)
      pick_node(view, "a2a", "all")
      assert marked(view, "a2a-requests") == [{"p50", "ascending"}]
      assert marked(view, "a2a-webhooks") == [{"Webhook", "ascending"}]
      assert marked(view, "a2a-failures") == [{"Last try, UTC", "descending"}]
      assert requests(view) == first(seeds, & &1.p50, :asc, 10)
    end
  end

  describe "Auth failures" do
    @reasons [
      {:host_not_allowed, 403, "Host not allowed", "Phantom"},
      {:origin_not_allowed, 403, "Origin not allowed", "Phantom"},
      {:request_too_large, 413, "Request too large", "Phantom"},
      {:unauthorized, 401, "Not signed in, or token refused", "Your router's connect/2"},
      {:forbidden, 403, "Forbidden", "Your router's connect/2"},
      {:rate_limited, 429, "Too many requests", "Your rate limiter"},
      {:banned, nil, "banned", "Your application"}
    ]

    # 28 requests, of which the page shows 10, for 7 reasons.
    defp seed_rejections(now) do
      Application.put_env(:phantom_mcp_dashboard, :history, auth_failures: true)

      for {{reason, status, text, by}, index} <- Enum.with_index(@reasons), n <- 0..index do
        number = index * 7 + n
        at = now - (rem(number * 11, 53) + 1) * 1_000_000
        path = "/mcp/#{String.pad_leading("#{number}", 2, "0")}"
        origin = if rem(number, 3) != 0, do: "https://#{rem(number * 5, 17)}.example"

        record(%{
          kind: :auth_failure,
          at: at,
          reason: reason,
          status: status,
          path: path,
          origin: origin
        })

        %{id: path, at: at, reason: text, status: status, by: by, origin: origin}
      end
      |> Enum.sort_by(& &1.at, :desc)
    end

    test "sorts the requests by each column before it cuts, from the latest", %{now: now} do
      seeds = seed_rejections(now)
      view = open("/runtime/auth-failures")
      assert marked(view, "auth-failures-recent") == [{"Time, UTC", "descending"}]

      assert cells(view, "#auth-failures-recent td:nth-child(3)") ==
               first(seeds, & &1.at, :desc, 10)

      assert_sorts(view, "auth-failures-recent", "td:nth-child(3)", seeds, 10, [
        {"Time, UTC", & &1.at},
        {"Reason", & &1.reason},
        {"Path", & &1.id},
        {"Origin", & &1.origin},
        {"Node", fn _request -> "one" end}
      ])
    end

    test "sorts the reasons by each column, from the most requests", %{now: now} do
      seeds =
        now
        |> seed_rejections()
        |> Enum.group_by(& &1.reason)
        |> Enum.map(fn {reason, [last | _] = all} ->
          %{last | id: reason} |> Map.put(:requests, length(all))
        end)
        |> Enum.sort_by(&{-&1.requests, -&1.at})

      view = open("/runtime/auth-failures")
      assert marked(view, "auth-failures-reasons") == [{"Requests", "descending"}]

      assert_sorts(view, "auth-failures-reasons", "td:first-child", seeds, 10, [
        {"Reason", & &1.id},
        {"Answer", & &1.status},
        {"Requests", & &1.requests},
        {"Last", & &1.at},
        {"Decided by", & &1.by}
      ])
    end

    test "keeps each table's sort on Refresh and over two nodes, also by node", %{now: now} do
      other = start_peer(:dashboard_sort_auth)
      config = [:phantom_mcp_dashboard, :history, [auth_failures: true]]
      :ok = :erpc.call(other, Application, :put_env, config)
      seeds = seed_rejections(now)

      for n <- 1..12 do
        record_on(other, %{kind: :auth_failure, at: now - 100_000_000 - n, reason: :forbidden})
      end

      view = open("/runtime/auth-failures")
      sort(view, "auth-failures-recent", "Path")
      sort(view, "auth-failures-reasons", "Answer")
      click(view, "#auth-failures button", "Refresh")
      pick_node(view, "auth-failures", "all")
      assert marked(view, "auth-failures-recent") == [{"Path", "ascending"}]
      assert marked(view, "auth-failures-reasons") == [{"Answer", "ascending"}]

      assert cells(view, "#auth-failures-recent td:nth-child(3)") ==
               first(seeds, & &1.id, :asc, 10)

      for direction <- [:asc, :desc] do
        sort(view, "auth-failures-recent", "Node")
        [first | _] = Enum.sort([to_string(node()), to_string(other)], direction)

        assert cells(view, "#auth-failures-recent td:nth-child(5)") ==
                 List.duplicate(first, 10)
      end
    end
  end

  describe "Clients" do
    # 104 clients, of which the page shows 100.
    defp seed_clients(now) do
      named =
        for n <- shuffled(1..103) do
          name = "client_#{String.pad_leading("#{n}", 3, "0")}"
          version = if rem(n, 5) != 0, do: "1.#{rem(n * 13, 103)}.0"

          protocol =
            Enum.at(["2025-11-25", "2026-07-28", "2025-06-18", "2020-01-01"], rem(n, 4))

          outcomes =
            List.duplicate(:ok, rem(n, 3)) ++ if(rem(n, 7) == 0, do: [:tool_error], else: [])

          outcomes = if outcomes == [], do: [:input_required], else: outcomes
          at = now - (rem(n * 29, 103) + 60) * 1_000_000

          for outcome <- outcomes do
            record(
              call(
                at: at,
                outcome: outcome,
                client_name: name,
                client_version: version,
                protocol_version: protocol,
                session_id: "ended"
              )
            )
          end

          answered = Enum.reject(outcomes, &(&1 == :input_required))

          %{
            id: name,
            name: name,
            version: version && rem(n * 13, 103),
            protocol: if(protocol != "2020-01-01", do: protocol),
            live: if(protocol != "2026-07-28", do: 0),
            calls: length(outcomes),
            rate:
              if(answered != [],
                do: Enum.count(answered, &(&1 == :tool_error)) / length(answered)
              ),
            last_at: at
          }
        end

      # Live, and it never called.
      for n <- 1..2 do
        id = Sessions.start(Sessions.id(n, "0000000#{n}"), %{"name" => " "})
        stream = Sessions.open_stream(id)
        on_exit(fn -> Process.exit(stream, :kill) end)
      end

      nameless = %{
        id: "Gave no name",
        name: nil,
        version: nil,
        protocol: "2025-11-25",
        live: 2,
        calls: 0,
        rate: nil,
        last_at: nil
      }

      # As text, so that the seeds are in the order that the page opens with.
      version = fn seed -> seed.version && "1.#{seed.version}.0" end

      Enum.sort_by(
        [nameless | named],
        &{-&1.calls, -(&1.live || 0), is_nil(&1.name), &1.name, version.(&1), &1.protocol}
      )
    end

    test "sorts by each column before it cuts to 100, and opens with the most calls", %{now: now} do
      seeds = seed_clients(now)
      view = open("/runtime/clients")
      assert marked(view, "clients-by-name") == [{"Calls", "descending"}]

      assert cells(view, "#clients-by-name td:first-child") ==
               first(seeds, & &1.calls, :desc, 100)

      assert_sorts(view, "clients-by-name", "td:first-child", seeds, 100, [
        {"Client", & &1.name},
        # 1.9.0 is before 1.10.0.
        {"Version", & &1.version},
        {"Protocol", & &1.protocol},
        {"Live sessions", & &1.live},
        {"Calls", & &1.calls},
        {"Failed", & &1.rate},
        {"Last call", & &1.last_at}
      ])
    end

    test "starts a sort at the first page, and keeps it on Refresh, the next page and another node",
         %{now: now} do
      other = start_peer(:dashboard_sort_clients)
      seeds = seed_clients(now)
      view = open("/runtime/clients")
      click(view, "#clients-rows button", "Next")
      sort(view, "clients-by-name", "Last call")
      assert has_element?(view, "#clients-rows", "Showing 1–100 of 104")

      click(view, "#clients button", "Refresh")
      click(view, "#clients-rows button", "Next")
      assert marked(view, "clients-by-name") == [{"Last call", "ascending"}]

      assert cells(view, "#clients-by-name td:first-child") ==
               seeds |> first(& &1.last_at, :asc, 104) |> Enum.drop(100)

      pick_node(view, "clients", other)
      pick_node(view, "clients", "all")
      assert marked(view, "clients-by-name") == [{"Last call", "ascending"}]

      assert cells(view, "#clients-by-name td:first-child") ==
               first(seeds, & &1.last_at, :asc, 100)
    end
  end

  describe "Session trace" do
    @outcome_texts [
      {[outcome: :ok], "OK"},
      {[outcome: :tool_error], "Tool error"},
      {[outcome: :jsonrpc_error, error_code: -32602], "-32602 Invalid params"},
      {[outcome: :exception, error_class: "MyApp.Gone"], "Exception"},
      {[outcome: :cancelled], "Cancelled"},
      {[outcome: nil], nil}
    ]

    # 50 calls, of which the page shows 20 at a time. In the order they were received.
    defp seed_calls(now, record \\ &record/1) do
      for {n, index} <- Enum.with_index(shuffled(1..50)) do
        took = if rem(n, 9) != 0, do: rem(n * 23, 50) * 100 + 100
        received_at = now - 60_000_000 + index * 1_000
        {attrs, text} = Enum.at(@outcome_texts, rem(n, 6))
        trace = if rem(n, 8) != 0, do: hex(rem(n, 7) * 1_000 + 7, 32)
        span = if rem(n, 5) != 0, do: hex(n * 7_919, 16)
        id = "call_#{String.pad_leading("#{n}", 2, "0")}"

        record.(
          call(
            [
              at: received_at + (took || 0),
              name: id,
              duration_us: took,
              trace_id: trace,
              span_id: span
            ] ++ attrs
          )
        )

        %{id: id, received_at: received_at, took: took, outcome: text, trace: trace, span: span}
      end
    end

    # Differs from the start, which is all that the page shows.
    defp hex(n, digits) do
      n
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(8, "0")
      |> String.pad_trailing(digits, "0")
    end

    defp open_trace(view_path \\ "/runtime/session-trace") do
      view = open(view_path)

      view
      |> element("#session-trace-find")
      |> render_submit(%{"session_or_trace_id" => @session})

      render_async(view, @timeout)
      view
    end

    @called "#session-trace-calls td:nth-child(2) code"

    test "sorts all of a session's calls by each column before it cuts to 20", %{now: now} do
      seeds = seed_calls(now)
      view = open_trace()
      latest = seeds |> Enum.map(& &1.id) |> Enum.take(-20)

      # Opens with the latest, in the order they were received.
      assert marked(view, "session-trace-calls") == [{"Received, UTC", "ascending"}]
      assert cells(view, @called) == latest
      assert has_element?(view, "#session-trace header", "Last 20 of 50 calls")

      sort(view, "session-trace-calls", "Received, UTC")
      assert marked(view, "session-trace-calls") == [{"Received, UTC", "descending"}]
      assert cells(view, @called) == Enum.reverse(latest)
      assert has_element?(view, "#session-trace header", "Last 20 of 50 calls")

      assert_sorts(view, "session-trace-calls", "td:nth-child(2) code", seeds, 20, [
        {"Call", & &1.id},
        {"Outcome", & &1.outcome},
        {"Took", & &1.took},
        {"Node", fn _call -> "one" end},
        {"Trace", & &1.trace},
        {"Span", & &1.span}
      ])

      assert has_element?(view, "#session-trace header", "Calls 1–20 of 50")
    end

    test "has every call once over its pages, whatever the sort", %{now: now} do
      seeds = seed_calls(now)
      view = open_trace()

      for {title, value} <- [{"Took", & &1.took}, {"Outcome", & &1.outcome}],
          direction <- [:asc, :desc] do
        sort(view, "session-trace-calls", title)
        pages = [cells(view, @called)]
        refute has_element?(view, "#session-trace button", "Show the previous calls")

        pages =
          Enum.reduce(1..2, pages, fn _page, pages ->
            click(view, "#session-trace button", "Show the next calls")
            [cells(view, @called) | pages]
          end)

        assert has_element?(view, "#session-trace header", "Calls 41–50 of 50")
        refute has_element?(view, "#session-trace button", "Show the next calls")
        assert pages |> Enum.reverse() |> Enum.concat() == first(seeds, value, direction, 50)

        click(view, "#session-trace button", "Show the previous calls")
        assert cells(view, @called) == Enum.at(pages, 1)
      end
    end

    test "goes back through the calls from the latest received, newest first", %{now: now} do
      newest_first = now |> seed_calls() |> Enum.map(& &1.id) |> Enum.reverse()
      view = open_trace()
      sort(view, "session-trace-calls", "Received, UTC")
      click(view, "#session-trace button", "Show earlier calls")
      assert cells(view, @called) == Enum.slice(newest_first, 20, 20)
      assert has_element?(view, "#session-trace header", "Calls 11–30 of 50")

      # Another sort starts over.
      sort(view, "session-trace-calls", "Received, UTC")
      assert cells(view, @called) == newest_first |> Enum.take(20) |> Enum.reverse()
      refute has_element?(view, "#session-trace button", "Show later calls")
    end

    test "starts a sort over when the next calls are picked while it loads", %{now: now} do
      {_peer, other} = Peer.start(:dashboard_sort_slow)
      seeds = seed_calls(now)
      view = open_trace("/hurried/session-trace")

      # Each read waits a second for it.
      os_pid = Peer.stick(other)
      on_exit(fn -> Peer.kill(os_pid, other) end)

      header = element(view, "#session-trace-calls th button", exactly("Took"))

      for {direction, said, button} <- [
            {:asc, "ascending", "Show earlier calls"},
            {:desc, "descending", "Show the next calls"}
          ] do
        # The page still shows the calls of the sort before.
        render_click(header)
        click(view, "#session-trace button", button)
        assert marked(view, "session-trace-calls") == [{"Took", said}]
        assert cells(view, @called) == first(seeds, & &1.took, direction, 20)
        assert has_element?(view, "#session-trace header", "Calls 1–20 of 50")
      end

      click(view, "#session-trace button", "Show the next calls")

      assert cells(view, @called) ==
               seeds |> first(& &1.took, :desc, 40) |> Enum.drop(20)
    end

    test "draws the calls that the table shows in the order they were received", %{now: now} do
      seeds = seed_calls(now)
      view = open_trace()
      sort(view, "session-trace-calls", "Took")
      shown = cells(view, @called)
      view |> element(".seg button", "Diagram") |> render_click()

      drawn =
        view
        |> render()
        |> then(&Regex.scan(~r/tools\/call (call_\d\d)/, &1, capture: :all_but_first))
        |> Enum.concat()
        |> Enum.uniq()

      assert drawn == for(%{id: id} <- seeds, id in shown, do: id)
    end

    test "keeps the sort for another ID, unless that has no such column", %{now: now} do
      seeds = seed_calls(now)
      trace = hd(seeds).trace
      of_trace = Enum.filter(seeds, &(&1.trace == trace))

      find = fn view ->
        view |> element("#session-trace-find") |> render_submit(%{"session_or_trace_id" => trace})
        render_async(view, @timeout)
      end

      view = open_trace()
      sort(view, "session-trace-calls", "Took")
      find.(view)
      assert marked(view, "session-trace-calls") == [{"Took", "ascending"}]
      assert cells(view, @called) == first(of_trace, & &1.took, :asc, 20)

      # One trace's calls would all have the same.
      view = open_trace()
      sort(view, "session-trace-calls", "Trace")
      find.(view)
      assert marked(view, "session-trace-calls") == [{"Received, UTC", "ascending"}]
      assert cells(view, @called) == Enum.map(of_trace, & &1.id)
    end

    test "sorts over the nodes, and keeps it on Refresh and another node", %{now: now} do
      other = start_peer(:dashboard_sort_trace)

      # Each node has some of the first 20.
      seeds =
        seed_calls(now, fn %{name: "call_" <> n} = call ->
          if rem(String.to_integer(n), 2) == 0, do: record(call), else: record_on(other, call)
        end)

      here = Enum.filter(seeds, &(&1.id =~ ~r/[02468]$/))
      view = open_trace()
      sort(view, "session-trace-calls", "Took")
      sort(view, "session-trace-calls", "Took")
      click(view, "#session-trace button", "Refresh")
      assert marked(view, "session-trace-calls") == [{"Took", "descending"}]
      assert cells(view, @called) == first(seeds, & &1.took, :desc, 20)

      pick_node(view, "session-trace", node())
      assert marked(view, "session-trace-calls") == [{"Took", "descending"}]
      assert cells(view, @called) == first(here, & &1.took, :desc, 20)

      # Without the column, it's in the order it opens with, from the start.
      pick_node(view, "session-trace", "all")
      for _direction <- [:asc, :desc], do: sort(view, "session-trace-calls", "Node")
      [last, _first] = Enum.sort([to_string(node()), to_string(other)], :desc)
      assert cells(view, "#session-trace-calls td:nth-child(5)") == List.duplicate(last, 20)
      click(view, "#session-trace button", "Show the next calls")
      pick_node(view, "session-trace", node())
      assert marked(view, "session-trace-calls") == [{"Received, UTC", "ascending"}]
      assert cells(view, @called) == here |> Enum.map(& &1.id) |> Enum.take(-20)
    end
  end

  describe "a reader" do
    @args %{"kind" => "all", "limit" => 5, "page" => 1, "find" => nil, "after" => nil}

    for {name, read, sorts} <- [
          {"calls", &CallReader.read/2, [rows: "failed", failures: "at"]},
          {"tasks", &TaskReader.read/2, [tasks: "state", waiting: "waiting", ended: "ended_at"]},
          {"A2A", &A2AReader.read/2,
           [requests: "busiest_agent", webhooks: "lost", failures: "at"]},
          {"auth failures", &AuthFailuresReader.read/2, [reasons: "requests", recent: "at"]},
          {"clients", &SessionReader.clients/2, [clients: "calls"]},
          {"a session trace", &SessionTraceReader.read/2, [calls: "received_at"]}
        ] do
      test "of #{name} sorts by a column it has, and rejects another" do
        sorts = Map.new(unquote(sorts), fn {table, by} -> {table, {by, :desc}} end)
        args = Map.merge(@args, %{"nodes" => [to_string(node())], "sorts" => sorts})
        read = unquote(Macro.escape(read))
        assert {:ok, %{sorts: ^sorts}} = read.(args, [])

        for {table, _sort} <- sorts do
          args = put_in(args["sorts"][table], {"colour", :asc})
          assert {:error, message} = read.(args, [])
          assert message =~ ~s(Can't sort by "colour", only by )
        end
      end
    end
  end
end
