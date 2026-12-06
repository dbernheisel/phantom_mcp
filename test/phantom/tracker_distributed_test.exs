defmodule Phantom.TrackerDistributedTest do
  use Phantom.Test.NodeCase

  alias Phantom.Test.Cluster
  alias Phantom.Test.RemoteMember
  alias Phantom.Tracker

  @node1 :"node1@127.0.0.1"
  @node2 :"node2@127.0.0.1"

  test "Group runs on every node" do
    assert Tracker.available?()
    assert @node1 in Group.nodes(Phantom.Group)
    assert @node2 in Group.nodes(Phantom.Group)
  end

  test "an entry on one node is seen on every node, under its own key" do
    session_id = unique("session")
    request_id = System.unique_integer([:positive])

    {pid, _results} =
      RemoteMember.start(@node1, [
        {:track_session, [:self, session_id, %{"name" => "remote"}]},
        {:track_request, [:self, request_id]}
      ])

    for node <- [node(), @node2] do
      eventually(fn -> on(node, :get_session, [session_id]) == pid end)
      assert {session_id, %{"name" => "remote", pid: pid}} in on(node, :list_sessions, [])
      assert on(node, :get_request, [request_id]) == pid
      assert on(node, :get_request, [Integer.to_string(request_id)]) == nil
    end
  end

  test "a message sent the moment a member joins on another node arrives" do
    for _attempt <- 1..20 do
      session_id = unique("session")
      {pid, _results} = RemoteMember.start(@node1, [{:subscribe_session, [session_id]}])

      Tracker.cast_session(session_id, :tools_updated)
      assert_receive {^pid, {:"$gen_cast", :tools_updated}}
      RemoteMember.stop(pid)
    end
  end

  test "messages from one sender arrive in the order sent" do
    session_id = unique("session")
    {pid, _results} = RemoteMember.start(@node1, [{:subscribe_session, [session_id]}])

    for n <- 1..100, do: Tracker.cast_session(session_id, n)

    received =
      for _n <- 1..100 do
        receive do
          {^pid, {:"$gen_cast", n}} -> n
        after
          1_000 -> flunk("a message never arrived")
        end
      end

    assert received == Enum.to_list(1..100)
  end

  test "a call reaches a session on another node" do
    session_id = unique("session")
    {_pid, _results} = RemoteMember.start(@node1, [{:subscribe_session, [session_id]}])

    assert Tracker.call_session(session_id, :ping) == {:called, @node1, :ping}
  end

  test "a notification reaches listeners on every node and counts them" do
    uri = "test:///#{unique("resource")}"
    {pid1, _results} = RemoteMember.start(@node1, [{:subscribe_resource, [uri]}])
    {pid2, _results} = RemoteMember.start(@node2, [{:subscribe_resource, [uri]}])

    eventually(fn ->
      Enum.count(Tracker.list_resource_listeners(), &match?({^uri, _meta}, &1)) == 2
    end)

    assert {:ok, 2} = Tracker.notify_resource_updated(uri)
    assert_receive {^pid1, {:"$gen_cast", {:resources_updated, [^uri]}}}
    assert_receive {^pid2, {:"$gen_cast", {:resources_updated, [^uri]}}}
  end

  test "an in-flight claim on one node is a duplicate on another" do
    session_id = unique("session")
    {pid, [:ok]} = RemoteMember.start(@node1, [{:track_in_flight, [session_id, 1]}])
    eventually(fn -> on(@node2, :in_flight, [session_id, 1]) == pid end)

    assert {_pid, [:duplicate]} =
             RemoteMember.start(@node2, [{:track_in_flight, [session_id, 1]}])
  end

  test "an entry leaves every node when its process ends" do
    session_id = unique("session")
    {pid, _results} = RemoteMember.start(@node1, [{:track_session, [:self, session_id]}])
    eventually(fn -> on(@node2, :get_session, [session_id]) == pid end)

    RemoteMember.stop(pid)

    for node <- [node(), @node2] do
      eventually(fn -> on(node, :get_session, [session_id]) == nil end)
    end
  end

  @tag :capture_log
  test "a node's entries leave the cluster when the node goes down" do
    {:ok, node3} = Cluster.spawn_node({:"node3@127.0.0.1", port: 4103})
    session_id = unique("session")
    {pid, _results} = RemoteMember.start(node3, [{:track_session, [:self, session_id]}])

    for node <- [node(), @node1, @node2] do
      eventually(fn -> on(node, :get_session, [session_id]) == pid end)
    end

    :rpc.cast(node3, :erlang, :halt, [])

    for node <- [node(), @node1, @node2] do
      eventually(fn -> on(node, :get_session, [session_id]) == nil end)
    end
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp on(node, function, args), do: :rpc.call(node, Tracker, function, args)

  defp eventually(fun, attempts \\ 250) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never became true")
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end
end
