defmodule Phantom.GroupRejoinTest do
  # Restarts the application's Group, so it runs alone.
  use ExUnit.Case, async: false

  @group Phantom.Group

  setup do
    # Handoff doesn't rejoin on its own; restart it for the tests after this one.
    on_exit(fn ->
      :ok = Supervisor.terminate_child(Phantom.Supervisor, Phantom.Event.Webhook.Handoff)
      {:ok, _} = Supervisor.restart_child(Phantom.Supervisor, Phantom.Event.Webhook.Handoff)
    end)
  end

  test "SessionMeta and Event.Buffer rejoin their groups after Group restarts" do
    data = Process.whereis(:"#{@group}_data")
    ref = Process.monitor(data)
    Process.exit(data, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert_member("phantom/session-meta", Process.whereis(Phantom.SessionMeta))
    assert_member("phantom/events", Process.whereis(Phantom.Event.Buffer))
  end

  defp assert_member(group, pid, attempts \\ 100) do
    cond do
      List.keymember?(local_members(group), pid, 0) ->
        :ok

      attempts == 0 ->
        flunk("#{inspect(pid)} did not rejoin #{group}")

      true ->
        Process.sleep(20)
        assert_member(group, pid, attempts - 1)
    end
  end

  # Group's tables are missing until it has restarted.
  defp local_members(group) do
    Group.local_members(@group, group)
  rescue
    ArgumentError -> []
  end
end
