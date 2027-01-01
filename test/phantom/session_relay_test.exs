defmodule Phantom.Session.RelayTest do
  use ExUnit.Case, async: true

  alias Phantom.Session.Relay
  alias Phantom.Tracker

  test "passes messages to its owner in order, marked as its own" do
    relay = Relay.start()

    Enum.each(1..100, &send(relay, &1))
    GenServer.cast(relay, :cast)

    for n <- 1..100, do: assert_receive({Relay, ^relay, ^n})
    assert_receive {Relay, ^relay, {:"$gen_cast", :cast}}
    assert {:messages, []} = Process.info(self(), :messages)
  end

  test "a call is answered by the owner" do
    relay = Relay.start()
    caller = Task.async(fn -> GenServer.call(relay, :question) end)

    assert_receive {Relay, ^relay, {:"$gen_call", from, :question}}
    GenServer.reply(from, :answer)

    assert Task.await(caller) == :answer
  end

  test "a caller that waits exits when the relay stops" do
    relay = Relay.start()
    caller = Task.async(fn -> catch_exit(GenServer.call(relay, :question)) end)
    assert_receive {Relay, ^relay, {:"$gen_call", _from, :question}}

    Relay.stop(relay)

    assert {:killed, {GenServer, :call, [^relay, :question, _timeout]}} = Task.await(caller)
  end

  test "stop/1 drops what the owner is yet to receive, and what is sent later" do
    relay = Relay.start()
    send(relay, :before)
    # The relay has passed it on once it answers.
    assert {:messages, _messages} = Process.info(relay, :messages)
    send(self(), :mine)

    Relay.stop(relay)
    send(relay, :late)

    assert {:messages, [:mine]} = Process.info(self(), :messages)
  end

  test "ends when its owner does" do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:relay, Relay.start()})
        Process.sleep(:infinity)
      end)

    assert_receive {:relay, relay}
    monitor = Process.monitor(relay)
    Process.exit(owner, :kill)

    assert_receive {:DOWN, ^monitor, :process, ^relay, :normal}
  end

  describe "Phantom.Tracker, for a process with a relay as its address" do
    setup context do
      relay = Relay.start()
      Tracker.put_address(relay)
      {:ok, relay: relay, id: to_string(context.test)}
    end

    test "finds the relay, and sends to it", %{relay: relay, id: id} do
      Tracker.track_session(self(), id)
      Tracker.subscribe_session(id)
      Tracker.subscribe_request(id, 1)
      Tracker.track_in_flight(id, 1)
      Tracker.subscribe_resource("file:///" <> id)

      assert Tracker.get_session(id) == relay
      assert Tracker.in_flight(id, 1) == relay
      assert Tracker.session_subscriber?(id)

      Tracker.cast_session(id, :to_session)
      Tracker.cast_request(id, 1, :to_request)
      Tracker.notify_resource_updated("file:///" <> id)

      assert_receive {Relay, ^relay, {:"$gen_cast", :to_session}}
      assert_receive {Relay, ^relay, {:"$gen_cast", :to_request}}
      assert_receive {Relay, ^relay, {:"$gen_cast", {:resources_updated, _uris}}}
      refute_received {:"$gen_cast", _message}
    end

    test "sends nowhere once the relay has stopped", %{relay: relay, id: id} do
      Tracker.subscribe_session(id)
      Relay.stop(relay)

      Tracker.cast_session(id, :late)

      assert {:messages, []} = Process.info(self(), :messages)
    end

    test "updates the metadata of the process's session", %{id: id} do
      Tracker.track_session(self(), id, %{"name" => "client"})

      Tracker.update_session_meta(id, %{"version" => "1"})

      assert %{"name" => "client", "version" => "1"} = Tracker.get_session_meta(id)
    end
  end
end
