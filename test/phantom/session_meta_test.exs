defmodule Phantom.SessionMetaTest do
  use ExUnit.Case, async: true

  alias Phantom.SessionMeta

  setup context do
    {:ok, id: "session-meta-#{context.test}"}
  end

  test "stores and reads session metadata", %{id: id} do
    assert SessionMeta.get(id) == nil
    :ok = SessionMeta.put(id, %{client_capabilities: %{elicitation: %{}}})
    assert SessionMeta.get(id) == %{client_capabilities: %{elicitation: %{}}}
  end

  test "deletes session metadata", %{id: id} do
    :ok = SessionMeta.put(id, %{client_info: %{"name" => "client"}})
    :ok = SessionMeta.delete(id)
    assert SessionMeta.get(id) == nil
  end

  test "expires session metadata after its time to live", %{id: id} do
    :ok = SessionMeta.put(id, %{client_info: %{}}, ttl: 0)
    assert SessionMeta.get(id) == nil
  end

  test "applies another node's writes", %{id: id} do
    message = {SessionMeta, :"other@127.0.0.1", {:put, id, %{client_info: %{}}, 60_000}}
    send(SessionMeta, message)
    :sys.get_state(SessionMeta)
    assert SessionMeta.get(id) == %{client_info: %{}}

    message = {SessionMeta, :"other@127.0.0.1", {:delete, id}}
    send(SessionMeta, message)
    :sys.get_state(SessionMeta)
    assert SessionMeta.get(id) == nil
  end

  test "lists every session, without keeping one longer", %{id: id} do
    :ok = SessionMeta.put(id, %{client_info: %{"name" => "client"}}, ttl: to_timeout(minute: 1))
    :ok = SessionMeta.put(id <> " expired", %{client_info: %{}}, ttl: 0)
    before = :ets.lookup(SessionMeta, id)

    sessions = Map.new(SessionMeta.list())
    assert sessions[id] == %{client_info: %{"name" => "client"}}
    refute is_map_key(sessions, id <> " expired")
    assert :ets.lookup(SessionMeta, id) == before
  end
end
