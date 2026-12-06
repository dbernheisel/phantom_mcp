defmodule Phantom.EventWebhookHandoffTest do
  use Phantom.Test.NodeCase

  alias Phantom.Event.Webhook.Delivery

  @router Test.MCP.Router
  @event "test.hooked"

  setup do
    Phantom.Cache.register(@router)
    test = self()

    plug = fn conn, _opts ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = JSON.decode!(body)
      send(test, {:webhook, message, Map.new(conn.req_headers)})

      case message do
        %{"type" => "verification", "challenge" => challenge} ->
          Plug.Conn.send_resp(conn, 200, JSON.encode!(%{challenge: challenge}))

        _message ->
          Plug.Conn.send_resp(conn, 204, "")
      end
    end

    {:ok, pid} =
      start_supervised({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{url: "http://127.0.0.1:#{port}/hooks"}
  end

  # Test modules aren't loaded on the peers, so the subscription is made with
  # Phantom.Test's functions, through :rpc.
  defp subscribe_on(node, url) do
    session =
      :rpc.call(node, Phantom.Test, :build_session, [
        @router,
        [protocol_version: "2026-07-28", principal: "user:1"]
      ])

    secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

    %{id: id} =
      :rpc.call(node, Phantom.Test, :subscribe_events, [
        session,
        @event,
        %{},
        [url: url, secret: secret]
      ])

    id
  end

  # A node that joins later can be disconnected by `:global` while the
  # others learn of it, so wait until it and its Group see every node. The
  # nodes are read on each attempt, since a node stopped by the previous test
  # can still be leaving.
  defp spawn_node(name, port) do
    [{:ok, node}] = Phantom.Test.Cluster.spawn([{name, port: port}])

    eventually(fn ->
      others = Enum.sort([node() | Node.list()] -- [node])

      Enum.each(others, &:rpc.call(node, Node, :connect, [&1]))
      Enum.sort(:rpc.call(node, Group, :nodes, [Phantom.Group])) == others
    end)

    node
  end

  defp eventually(fun) do
    Enum.find_value(1..300, fn _attempt -> fun.() || (Process.sleep(10) && nil) end) ||
      flunk("timed out")
  end

  defp delivered_on(id) do
    case Delivery.whereis(id) do
      nil -> nil
      pid -> node(pid)
    end
  end

  test "a node that stops hands its deliveries to another node", %{url: url} do
    node = spawn_node(:"handoff1@127.0.0.1", 4103)
    id = subscribe_on(node, url)
    assert eventually(fn -> delivered_on(id) == node end)

    :ok = :rpc.call(node, :init, :stop, [])

    other = eventually(fn -> delivered_on(id) not in [nil, node] && delivered_on(id) end)
    assert other in [node() | Node.list()]

    :rpc.call(other, Phantom.Event, :emit, [@router, @event, [event_id: "after-stop", data: %{}]])

    assert_receive {:webhook, %{"eventId" => "after-stop"}, %{"x-mcp-subscription-id" => ^id}},
                   5_000
  end

  test "a node that disappears has its deliveries taken over", %{url: url} do
    node = spawn_node(:"handoff2@127.0.0.1", 4104)
    id = subscribe_on(node, url)
    assert eventually(fn -> delivered_on(id) == node end)

    :rpc.cast(node, :erlang, :halt, [])

    other = eventually(fn -> delivered_on(id) not in [nil, node] && delivered_on(id) end)
    :rpc.call(other, Phantom.Event, :emit, [@router, @event, [event_id: "after-halt", data: %{}]])

    assert_receive {:webhook, %{"eventId" => "after-halt"}, %{"x-mcp-subscription-id" => ^id}},
                   5_000
  end
end
