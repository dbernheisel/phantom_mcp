defmodule Phantom.TrackerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Tracker

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp in_process(fun) do
    test = self()
    pid = spawn_link(fn -> send(test, {:done, fun.()}) && Process.sleep(:infinity) end)
    assert_receive {:done, result}
    {pid, result}
  end

  test "is available when Group is loaded" do
    assert Tracker.available?()
  end

  describe "keys" do
    test "keep integer and binary request IDs apart" do
      id = System.unique_integer([:positive])
      Tracker.track_request(self(), id)

      assert Tracker.get_request(id) == self()
      assert Tracker.get_request(Integer.to_string(id)) == nil
    end

    test "accept resource URIs that end in a slash" do
      uri = "file:///#{unique("dir")}/"
      Tracker.subscribe_resource(uri)

      assert {uri, %{pid: self()}} in Tracker.list_resource_listeners()
      assert {:ok, 1} = Tracker.notify_resource_updated(uri)
      assert_receive {:"$gen_cast", {:resources_updated, [^uri]}}
    end
  end

  test "lists sessions by ID with their metadata" do
    session_id = unique("session")
    Tracker.track_session(self(), session_id, %{"name" => "client"})

    assert {session_id, %{"name" => "client", pid: self()}} in Tracker.list_sessions()
    assert [{^session_id, %{pid: pid}}] = Tracker.list_session_streams(session_id)
    assert pid == self()
    assert Tracker.get_session(session_id) == self()
  end

  test "a process's entries end with it" do
    session_id = unique("session")
    {pid, :ok} = in_process(fn -> Tracker.track_session(self(), session_id) end)
    assert Tracker.get_session(session_id) == pid

    Process.unlink(pid)
    Process.exit(pid, :kill)
    wait_until(fn -> Tracker.get_session(session_id) == nil end)
  end

  test "untrack/1 leaves everything the process joined, so a reused process starts clean" do
    session_id = unique("session")
    task_id = unique("task")
    uri = "test:///#{unique("resource")}"

    Tracker.track_session(self(), session_id)
    Tracker.subscribe_session(session_id)
    Tracker.subscribe_resource(uri)
    Tracker.subscribe_task(task_id)

    assert :ok = Tracker.untrack(self())

    assert Tracker.get_session(session_id) == nil
    assert {:ok, 0} = Tracker.notify_resource_updated(uri)
    assert {:ok, 0} = Tracker.notify_task_updated(task_id)
    Tracker.cast_session(session_id, :finish)
    refute_receive {:"$gen_cast", :finish}, 50
  end

  describe "in-flight claims" do
    test "the first claim holds until released" do
      session_id = unique("session")

      assert :ok = Tracker.track_in_flight(session_id, 1)
      assert Tracker.in_flight(session_id, 1) == self()
      assert {_pid, :duplicate} = in_process(fn -> Tracker.track_in_flight(session_id, 1) end)

      assert :ok = Tracker.untrack_in_flight(session_id, 1)
      assert Tracker.in_flight(session_id, 1) == nil
      assert {_pid, :ok} = in_process(fn -> Tracker.track_in_flight(session_id, 1) end)
    end

    test "are per session" do
      assert :ok = Tracker.track_in_flight(unique("session"), 1)
      assert :ok = Tracker.track_in_flight(unique("session"), 1)
    end
  end

  test "notify_elicitation_complete/1 asks the waiting session to send the notification" do
    elicitation_id = unique("elicitation")
    Tracker.track_request(self(), elicitation_id, %{type: :elicitation})

    assert {:ok, 1} = Tracker.notify_elicitation_complete(elicitation_id)
    assert_receive {:"$gen_cast", {:elicitation_complete, ^elicitation_id}}
  end

  describe "session messages" do
    test "reach every process subscribed to the session, once each" do
      session_id = unique("session")
      Tracker.subscribe_session(session_id)
      Tracker.subscribe_session(session_id)

      Tracker.cast_session(session_id, :tools_updated)
      assert_receive {:"$gen_cast", :tools_updated}
      refute_receive {:"$gen_cast", :tools_updated}, 50
    end

    test "don't reach another session" do
      Tracker.subscribe_session(unique("session"))
      Tracker.cast_session(unique("session"), :tools_updated)
      refute_receive {:"$gen_cast", :tools_updated}, 50
    end
  end

  test "still starts as a child, and warns that the child is deprecated", ctx do
    Phantom.Test.Warnings.forget_on_exit(ctx.test)

    log =
      capture_log(fn ->
        assert {:ok, :undefined} =
                 start_supervised({Tracker, name: Tracker, pubsub_server: ctx.test})
      end)

    assert log =~ "The `Phantom.Tracker` child is deprecated and starts nothing"
    assert log =~ "Phantom 0.11 removes it"
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
