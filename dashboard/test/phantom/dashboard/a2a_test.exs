defmodule Phantom.Dashboard.A2ATest do
  # Uses the application's own history, and starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.A2A.PushConfig
  alias Phantom.A2A.TaskRef
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.DashboardTest.BrokenStore
  alias Phantom.DashboardTest.MCP
  alias Phantom.DashboardTest.MCPRouter
  alias Phantom.DashboardTest.OrdersRouter
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.WebhookClient

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup do
    History.trim(0)
    # A router with an agent, which this node only finds once it's loaded.
    Code.ensure_loaded!(MCPRouter)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)
  end

  defp ago(seconds), do: System.system_time(:microsecond) - seconds * 1_000_000

  defp request(agent, method, attrs \\ []) do
    Map.merge(
      %{
        at: ago(60),
        method: method,
        name: agent,
        agent_id: agent,
        duration_us: 5_000,
        outcome: :ok,
        error_code: nil
      },
      Map.new(attrs)
    )
  end

  defp push(host, attrs) do
    Map.merge(
      %{
        at: ago(60),
        method: "a2a/push",
        name: host,
        task_id: "t-7f20c1-and-more",
        config_id: "c1",
        update: :status,
        duration_us: 5_000,
        attempt: 1,
        retries_left: 0,
        outcome: :ok,
        error_code: nil,
        error_class: nil
      },
      Map.new(attrs)
    )
  end

  defp failed(attrs \\ []),
    do:
      Keyword.merge([outcome: :delivery_failed, error_code: 503, error_class: "http_5xx"], attrs)

  # Every try of an update that took this many, each a second after the one before.
  defp push_until(host, last_at, tries, last, attrs \\ []) do
    for try <- 1..tries do
      outcome = if try == tries, do: last, else: failed(retries_left: 4 - try)

      [at: ago(last_at + tries - try), attempt: try, retries_left: 0]
      |> Keyword.merge(attrs)
      |> Keyword.merge(outcome)
      |> then(&record(push(host, &1)))
    end
  end

  defp record(entry), do: :ok = History.record(entry)

  defp open(path \\ "/runtime/a2a") do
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

  defp words([number, {"span", [{"class", "unit"}], unit} | nodes]) when is_binary(number),
    do: String.split(number <> Enum.join(unit)) ++ words(nodes)

  defp words(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &words/1)
  defp words({:comment, _comment}), do: []
  defp words(text), do: String.split(text)

  defp requests(view), do: texts(view, "#a2a-requests tbody tr")
  defp webhooks(view), do: texts(view, "#a2a-webhooks tbody tr")

  # Without when each was last tried.
  defp failures(view) do
    for row <- texts(view, "#a2a-failures tbody tr"),
        do: String.replace(row, ~r/^(\d{4}-\d\d-\d\d )?\d\d:\d\d:\d\d /, "")
  end

  describe "the requests" do
    test "are counted by agent and method, the agent with the most first" do
      for _request <- 1..3, do: record(request("billing", "SendMessage", duration_us: 620_000))
      for _request <- 1..2, do: record(request("orders", "GetTask"))

      for n <- 1..20,
          do: record(request("orders", "SendMessage", duration_us: n * 100_000))

      record(request("orders", "SendStreamingMessage", duration_us: 72_000_000))
      record(request("orders", "CancelTask", duration_us: 18_000_000))

      view = open()
      assert has_element?(view, "#a2a header", "27 requests")

      assert requests(view) == [
               "orders SendMessage 20 0% 1.0 s 1.9 s –",
               "orders GetTask 2 0% 5 ms – –",
               "orders CancelTask 1 0% 18.0 s – –",
               "orders SendStreamingMessage 1 0% 1m 12s – –",
               "billing SendMessage 3 0% 620 ms – –"
             ]
    end

    test "failed when they were answered with an error or raised" do
      for _request <- 1..8, do: record(request("orders", "SendMessage"))

      record(request("orders", "SendMessage", outcome: :jsonrpc_error, error_code: -32_602))
      record(request("orders", "SendMessage", outcome: :exception, error_class: "RuntimeError"))
      for _request <- 1..99, do: record(request("orders", "GetTask"))
      record(request("orders", "GetTask", outcome: :jsonrpc_error, error_code: -32_001))

      view = open()

      assert requests(view) == [
               "orders GetTask 100 1% 5 ms 5 ms 5 ms",
               "orders SendMessage 10 20% 5 ms – –"
             ]

      assert texts(view, "#a2a-requests td.hot") == ["20%"]
    end

    test "are only other agents', whatever method they ask for" do
      record(%{at: ago(60), method: "tools/call", name: "echo", outcome: :ok, duration_us: 5})
      record(%{at: ago(60), method: "mine", name: "the application's own"})
      record(request("orders", "message/send", outcome: :jsonrpc_error, error_code: -32_601))
      record(request("orders", "a2a/push", outcome: :jsonrpc_error, error_code: -32_601))

      view = open()

      assert requests(view) == [
               "orders a2a/push 1 100% 5 ms – –",
               "orders message/send 1 100% 5 ms – –"
             ]

      assert webhooks(view) == []
    end

    test "are shown a few at a time, with a long name cut short" do
      for n <- 1..11, do: record(request("agent-#{n}", "GetTask"))
      record(request("orders", String.duplicate("m", 10_000)))

      view = open()
      assert length(requests(view)) == 10
      assert has_element?(view, "#a2a-more-requests", "Showing 10 of 12.")

      click(view, "#a2a-more-requests button", "Show more")
      assert length(requests(view)) == 12
      refute has_element?(view, "#a2a-more-requests")
      assert Enum.all?(requests(view), &(byte_size(&1) < 300))
    end
  end

  describe "the pushes" do
    test "are counted by webhook, the ones that lose updates first" do
      for n <- 1..3, do: push_until("ops.partner.example", 2_250 + n * 10, 1, outcome: :ok)
      for n <- 1..2, do: push_until("ops.partner.example", n * 10, 4, failed())
      for n <- 1..3, do: push_until("hooks.acme.example", 30 + n * 10, 1, outcome: :ok)
      push_until("hooks.acme.example", 20, 2, outcome: :ok)

      view = open()
      assert has_element?(view, "#a2a header", "9 updates pushed")

      assert webhooks(view) == [
               "ops.partner.example 5 3 2 2 0 6 37m ago",
               "hooks.acme.example 4 4 0 0 0 1 20 s ago"
             ]

      assert texts(view, "#a2a-webhooks td.hot") == ["2", "2"]
    end

    test "that were dropped are counted, and weren't pushed" do
      push_until("ops.partner.example", 60, 1, outcome: :ok)

      for _dropped <- 1..2 do
        record(
          push("ops.partner.example",
            outcome: :dropped,
            error_class: "queue_full",
            attempt: nil,
            retries_left: nil
          )
        )
      end

      view = open()
      assert webhooks(view) == ["ops.partner.example 3 1 2 0 2 0 1m ago"]
      assert texts(view, "#a2a-webhooks td.hot") == ["2", "2"]
      assert has_element?(view, "#a2a header", "1 update pushed")
      refute has_element?(view, "#a2a-failures")
      assert has_element?(view, "#a2a", "No push failed.")
    end

    test "that failed say how it ended, the last tried first" do
      push_until("ops.partner.example", 10, 4, failed())
      artifact = [update: :artifact, task_id: "t-02be94-and-more"]

      timed_out = failed(error_code: nil, error_class: "timeout")
      push_until("ops.partner.example", 20, 4, timed_out, artifact)
      push_until("hooks.acme.example", 30, 2, [outcome: :ok], task_id: "t-3")
      push_until("hooks.acme.example", 40, 1, failed(error_code: 404), config_id: "c2")
      push_until("hooks.acme.example", 50, 1, [outcome: :ok], config_id: "c3")

      view = open()

      assert failures(view) == [
               "ops.partner.example t-7f20c1… Status 503 Gave up after 4 tries",
               "ops.partner.example t-02be94… Artifact Timed out Gave up after 4 tries",
               "hooks.acme.example … Status 503 Delivered on try 2",
               "hooks.acme.example t-7f20c1… Status 404 Gave up after 1 try"
             ]

      assert texts(view, "#a2a-failures td.hot") == [
               "Gave up after 4 tries",
               "Gave up after 4 tries",
               "Gave up after 1 try"
             ]
    end

    test "tell why there's no HTTP status" do
      for {class, n} <- Enum.with_index(~w[timeout tls_error connection_refused], 1) do
        record(
          push("a.example",
            at: ago(n),
            config_id: class,
            outcome: :delivery_failed,
            error_class: class
          )
        )
      end

      record(
        push("a.example",
          at: ago(9),
          outcome: :exception,
          error_class: "MatchError",
          retries_left: 2
        )
      )

      assert failures(open()) == [
               "a.example t-7f20c1… Status Timed out Gave up after 1 try",
               "a.example t-7f20c1… Status TLS error Gave up after 1 try",
               "a.example t-7f20c1… Status No connection Gave up after 1 try",
               "a.example t-7f20c1… Status MatchError Failed on try 1 of 3"
             ]
    end

    test "that may be tried again haven't given up, and are one update" do
      record(push("a.example", [at: ago(9)] ++ failed(attempt: 1, retries_left: 3)))
      record(push("a.example", [at: ago(8)] ++ failed(attempt: 2, retries_left: 2)))

      view = open()
      assert webhooks(view) == ["a.example 1 0 0 0 0 1 –"]
      assert failures(view) == ["a.example t-7f20c1… Status 503 Failed on try 2 of 4"]
      assert texts(view, "#a2a-failures td.warn") == ["Failed on try 2 of 4"]
    end

    test "have the next update of the same task apart" do
      push_until("a.example", 30, 4, failed())
      push_until("a.example", 20, 4, failed())
      push_until("a.example", 10, 2, outcome: :ok)

      view = open()
      assert webhooks(view) == ["a.example 3 1 2 2 0 7 10 s ago"]

      assert failures(view) == [
               "a.example t-7f20c1… Status 503 Delivered on try 2",
               "a.example t-7f20c1… Status 503 Gave up after 4 tries",
               "a.example t-7f20c1… Status 503 Gave up after 4 tries"
             ]
    end

    test "are still one update when others of the same task are dropped between its tries" do
      dropped = [outcome: :dropped, error_class: "queue_full", attempt: nil, retries_left: nil]
      record(push("a.example", [at: ago(9)] ++ failed(attempt: 1, retries_left: 1)))
      record(push("a.example", [at: ago(8)] ++ dropped))
      record(push("a.example", [at: ago(7)] ++ failed(attempt: 2, retries_left: 0)))

      view = open()
      assert webhooks(view) == ["a.example 2 0 2 1 1 1 –"]
      assert failures(view) == ["a.example t-7f20c1… Status 503 Gave up after 2 tries"]
    end

    test "are told apart by their tries when an application delivers several at once" do
      record(push("a.example", [at: ago(9)] ++ failed(attempt: 1, retries_left: 9)))
      record(push("a.example", [at: ago(8)] ++ failed(attempt: 1, retries_left: 9)))
      record(push("a.example", at: ago(7), attempt: 2, retries_left: 0))
      record(push("a.example", at: ago(6), attempt: 2, retries_left: 0))

      view = open()
      assert ["a.example 2 2 0 0 0 2 " <> _ago] = webhooks(view)

      assert failures(view) ==
               List.duplicate("a.example t-7f20c1… Status 503 Delivered on try 2", 2)
    end

    test "say what is known, whichever of the try and the retries left an application gives" do
      for {attempt, left, outcome} <- [
            {nil, nil, "Failed"},
            {nil, 2, "Failed"},
            {nil, 0, "Gave up"},
            {1, nil, "Failed on try 1"},
            {1, 2, "Failed on try 1 of 3"},
            {1, 0, "Gave up after 1 try"}
          ] do
        History.trim(0)
        record(push("a.example", failed(attempt: attempt, retries_left: left)))
        assert failures(open()) == ["a.example t-7f20c1… Status 503 #{outcome}"]
      end
    end

    test "are put together by their try alone" do
      record(push("a.example", [at: ago(9)] ++ failed(attempt: 1, retries_left: nil)))
      record(push("a.example", at: ago(8), attempt: 2, retries_left: nil))

      view = open()
      assert ["a.example 1 1 0 0 0 1 " <> _ago] = webhooks(view)
      assert failures(view) == ["a.example t-7f20c1… Status 503 Delivered on try 2"]
    end

    test "whose first tries have dropped out of the history still say which try it was" do
      record(push("a.example", attempt: 3))
      assert failures(open()) == ["a.example t-7f20c1… Status – Delivered on try 3"]
    end

    test "that the application delivers without saying which try it is stand alone" do
      record(push("a.example", [at: ago(9)] ++ failed(attempt: nil, retries_left: nil)))
      record(push("a.example", at: ago(8), attempt: nil, retries_left: nil))

      view = open()
      assert webhooks(view) == ["a.example 2 1 0 0 0 0 8 s ago"]
      assert failures(view) == ["a.example t-7f20c1… Status 503 Failed"]
    end

    test "are shown a few at a time" do
      for n <- 1..11 do
        record(push("host-#{n}.example", [config_id: "c#{n}"] ++ failed()))
      end

      view = open()
      assert length(webhooks(view)) == 10
      assert length(failures(view)) == 10

      click(view, "#a2a-more-failures button", "Show more")
      assert length(failures(view)) == 11
      assert length(webhooks(view)) == 10

      click(view, "#a2a-more-webhooks button", "Show more")
      assert length(webhooks(view)) == 11
    end
  end

  describe "without requests or pushes" do
    test "says that recording is off, and how to turn it on" do
      view = open()
      assert has_element?(view, "#a2a", "Phantom isn't recording calls.")
      assert has_element?(view, "#a2a details", "config :phantom_mcp_dashboard, :history")
      refute has_element?(view, "#a2a table")
    end

    test "says so once recording is on" do
      start_supervised!(Recorder)
      view = open()
      assert has_element?(view, "#a2a", "No A2A requests yet")
      assert has_element?(view, "#a2a", "No updates pushed to a webhook yet")
      refute has_element?(view, "#a2a table")
    end

    test "doesn't say that there were none when others may have pushed them out" do
      start_supervised!(Recorder)
      record(%{at: ago(60), method: "tools/call", name: "echo", outcome: :ok})
      view = open()
      assert has_element?(view, "#a2a", "No A2A requests in the history")
      assert has_element?(view, "#a2a", "No updates pushed to a webhook in the history")
      assert has_element?(view, "#a2a-history", "goes back to")
    end

    test "still shows what was recorded before recording was turned off" do
      record(request("orders", "GetTask"))
      view = open()
      assert [_request] = requests(view)
      assert has_element?(view, "#a2a-history", "isn't recorded now")
    end
  end

  describe "on several nodes" do
    setup do
      {peer, other} = Peer.start(:dashboard_a2a)
      on_exit(fn -> Peer.stop(peer, other) end)
      %{other: other}
    end

    test "adds up what each has", %{other: other} do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])

      here = [
        request("orders", "GetTask", duration_us: 1_000),
        push("a.example", [at: ago(30)] ++ failed(attempt: 1, retries_left: 3))
      ]

      there = [
        request("orders", "GetTask", duration_us: 3_000, outcome: :jsonrpc_error),
        request("billing", "GetTask"),
        push(
          "a.example",
          [at: ago(20), task_id: "t-91c07e-and-more"] ++ failed(attempt: 2, retries_left: 0)
        )
      ]

      Enum.each(here, &record/1)
      for entry <- there, do: :ok = :erpc.call(other, History, :record, [entry])

      view = open()
      assert requests(view) == ["orders GetTask 1 0% 1 ms – –"]

      view = open("/runtime/a2a?node=all")

      assert requests(view) == [
               "orders GetTask 2 50% 1 ms – –",
               "billing GetTask 1 0% 5 ms – –"
             ]

      assert webhooks(view) == ["a.example 2 0 1 1 0 1 –"]

      assert failures(view) == [
               "a.example t-91c07e… Status 503 Gave up after 2 tries",
               "a.example t-7f20c1… Status 503 Failed on try 1 of 4"
             ]
    end

    test "puts an update's tries on different nodes together", %{other: other} do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      first = push("a.example", [at: ago(9)] ++ failed(attempt: 1, retries_left: 9))
      :ok = :erpc.call(other, History, :record, [first])
      record(push("a.example", at: ago(8), attempt: 2, retries_left: 0))

      view = open("/runtime/a2a?node=all")
      assert ["a.example 1 1 0 0 0 1 " <> _ago] = webhooks(view)
      assert failures(view) == ["a.example t-7f20c1… Status 503 Delivered on try 2"]
    end

    test "names the routers without agents, unless one has some", %{other: other} do
      {:ok, _apps} = :erpc.call(other, Application, :ensure_all_started, [:phantom_mcp_dashboard])
      :ok = :erpc.call(other, History, :record, [%{at: ago(60), method: "mine"}])

      view = open("/runtime/a2a?node=#{other}")
      assert has_element?(view, "#a2a", "No A2A requests in the history on #{other}.")

      :erpc.call(other, Code, :ensure_loaded!, [OrdersRouter])
      view = open("/runtime/a2a?node=#{other}")

      assert texts(view, "#a2a-no-agents") == [
               "Phantom.DashboardTest.OrdersRouter has no A2A agents."
             ]

      refute has_element?(view, "#a2a", "No A2A requests")
      assert has_element?(view, "#a2a", "No updates pushed to a webhook")

      view = open("/runtime/a2a?node=all")
      refute has_element?(view, "#a2a-no-agents")
      assert has_element?(view, "#a2a", "No A2A requests in the history.")

      :ok = :erpc.call(other, History, :record, [request("removed-since", "GetTask")])
      view = open("/runtime/a2a?node=#{other}")
      refute has_element?(view, "#a2a-no-agents")
      assert [_request] = requests(view)
    end

    test "names one that doesn't answer, beside what the others have", %{other: other} do
      start_supervised!(Recorder)
      view = open("/runtime/a2a?node=all")
      assert has_element?(view, "#a2a [role=alert]", "Partial: #{other}: ")
      assert has_element?(view, "#a2a", "No A2A requests yet on the nodes that answered.")

      record(request("orders", "GetTask"))
      assert [_request] = requests(open("/runtime/a2a?node=all"))

      view = open("/runtime/a2a?node=#{other}")
      assert has_element?(view, "#a2a [role=alert]", to_string(other))
      refute has_element?(view, "#a2a", "No A2A requests")
      refute has_element?(view, "#a2a", "isn't recording")
    end
  end

  describe "from real requests" do
    setup do
      Phantom.Cache.register(MCPRouter)
      start_supervised!(Recorder)
      Application.put_env(:phantom_mcp, :webhook_client, WebhookClient)
      on_exit(fn -> Application.delete_env(:phantom_mcp, :webhook_client) end)
    end

    defp send_message(text) do
      message = %{"messageId" => "m1", "role" => "ROLE_USER", "parts" => [%{"text" => text}]}

      body = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "SendMessage",
        "params" => %{"message" => message}
      }

      :post
      |> Plug.Test.conn("/assistant", JSON.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("a2a-version", "1.0")
      |> Phantom.A2A.Plug.call(Phantom.A2A.Plug.init(router: MCPRouter))
    end

    test "neither a redacted field, a message, nor more of a webhook than its host appears" do
      MCP.modern("1", "tools/call", MCP.tool("secret", %{"token" => "field_s3cret"}))
      assert_receive {:conn, _conn}, @timeout

      send_message("message_s3cret")
      assert_raise RuntimeError, fn -> send_message("explode raised_s3cret") end

      start_supervised!({WebhookClient, [503, 200, 503, 503]})

      config = %PushConfig{
        id: "c1",
        task_id: "t-7f20c1-id_s3cret",
        url: "http://user:url_s3cret@127.0.0.1/hook_s3cret?token=s3cret",
        token: "token_s3cret",
        authentication: %{scheme: "Bearer", credentials: "credentials_s3cret"}
      }

      ref = %TaskRef{router: MCPRouter, agent_id: "assistant", task_id: config.task_id}
      done = %{Phantom.A2A.Task.status(:completed, "update_s3cret") | task_id: config.task_id}

      capture_log(fn ->
        for _update <- 1..2, do: Phantom.A2A.Push.deliver_async(config, done, ref)
        wait_for_pushes(4)
      end)

      view = open()
      assert ["assistant SendMessage 2 50% " <> _] = requests(view)
      assert ["127.0.0.1 2 1 1 1 0 2 " <> _] = webhooks(view)

      assert failures(view) == [
               "127.0.0.1 t-7f20c1… Status 503 Gave up after 2 tries",
               "127.0.0.1 t-7f20c1… Status 503 Delivered on try 2"
             ]

      refute render(view) =~ "s3cret"
    end

    defp wait_for_pushes(count, tries \\ 500) do
      cond do
        length(History.list(method: "a2a/push")) == count ->
          :ok

        tries == 0 ->
          flunk("the pushes weren't recorded")

        true ->
          Process.sleep(10)
          wait_for_pushes(count, tries - 1)
      end
    end
  end

  test "works alone in the host's own LiveView" do
    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive, session: %{"page" => Phantom.Dashboard.A2A})

    render_async(view, @timeout)
    refute has_element?(view, "nav")

    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    assert has_element?(view, "#page-nodes option[selected][value=all]")
  end

  @tag :capture_log
  test "names a node whose store fails, without the exception's text" do
    Application.put_env(:phantom_mcp_dashboard, :history, store: BrokenStore)
    view = open()
    assert has_element?(view, "#a2a [role=alert]", "couldn't read its history: RuntimeError")
    refute render(view) =~ "broken"
  end

  test "is behind the host's router" do
    assert build_conn() |> get("/staff/runtime/a2a") |> response(403)
  end
end
