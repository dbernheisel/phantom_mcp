defmodule Phantom.SessionCallTest do
  use ExUnit.Case, async: true

  defp start_stream(session_id, delay, spawn \\ &spawn_link/1) do
    spawn.(fn ->
      Process.sleep(delay)
      Phantom.Tracker.subscribe_session(session_id)

      receive do
        {:"$gen_call", from, message} -> GenServer.reply(from, {:handled, message})
      end

      Process.sleep(:infinity)
    end)
  end

  test "reaches a session stream that subscribes after the call starts" do
    start_stream("late-#{inspect(self())}", 300)

    assert Phantom.Tracker.call_session("late-#{inspect(self())}", :set_level, 2_000) ==
             {:handled, :set_level}
  end

  test "returns the first reply once" do
    start_stream("ready-#{inspect(self())}", 0)
    Process.sleep(50)

    assert Phantom.Tracker.call_session("ready-#{inspect(self())}", :set_level, 2_000) ==
             {:handled, :set_level}

    refute_receive _
  end

  test "is an error when no stream answers in time" do
    assert Phantom.Tracker.call_session("missing-#{inspect(self())}", :set_level, 300) == :error
  end

  test "reaches the stream that replaces one that ends during the call" do
    session_id = "replaced-#{inspect(self())}"
    test = self()

    spawn(fn ->
      Phantom.Tracker.track_session(self(), session_id, %{})
      send(test, :tracked)

      receive do
        {:"$gen_call", _from, _message} ->
          start_stream(session_id, 0, &spawn/1)
          Process.exit(self(), :kill)
      end
    end)

    assert_receive :tracked
    session = Phantom.Session.new(session_id, tracked: true)
    assert Phantom.Tracker.get_session(session)

    assert Phantom.Session.set_log_level(session, nil, "debug") ==
             {:handled, {:set_log_level, "debug"}}
  end
end
