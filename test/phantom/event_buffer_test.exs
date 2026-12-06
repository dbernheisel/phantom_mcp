defmodule Phantom.EventBufferTest do
  use ExUnit.Case, async: true

  alias Phantom.Event.Buffer

  @router Test.MCP.Router

  setup context do
    {:ok, name: "buffer.#{System.unique_integer([:positive])}.#{context.line}"}
  end

  test "stores another node's events", %{name: name} do
    {:ok, _} = Buffer.subscribe(@router, name)
    %{cursor: cursor} = Buffer.fetch(@router, name, nil, [])
    key = {System.os_time(:microsecond) + 1_000, 1, 1}
    occurrence = %{event_id: "remote", cursor: nil}

    message = {Buffer, :"other@127.0.0.1", {:insert, @router, name, key, occurrence}}
    send(Buffer, message)

    assert_receive {:phantom_event, @router, ^name}

    assert %{events: [%{event_id: "remote"}]} =
             Buffer.fetch(@router, name, cursor, max_events: 10)
  end

  # A node in a rolling deploy can emit for a router this node doesn't have.
  test "ignores another node's events for a router it doesn't have", %{name: name} do
    pid = Process.whereis(Buffer)
    key = {System.os_time(:microsecond), 1, 1}
    occurrence = %{event_id: "unknown", cursor: nil}

    send(Buffer, {Buffer, :"other@127.0.0.1", {:insert, Missing.Router, name, key, occurrence}})
    :sys.get_state(Buffer)

    assert Process.whereis(Buffer) == pid
  end

  test "ends subscriptions when another node terminates the type", %{name: name} do
    {:ok, _} = Buffer.subscribe(@router, name)

    message = {Buffer, :"other@127.0.0.1", {:terminate, @router, name, :gone}}
    send(Buffer, message)

    assert_receive {:phantom_event_terminate, @router, ^name, :gone}
  end
end
