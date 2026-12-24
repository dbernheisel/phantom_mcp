defmodule Phantom.DashboardTest.Sessions do
  # Sessions as Phantom keeps them, on this node or, with :erpc, on another.
  alias Phantom.SessionMeta
  alias Phantom.Tracker

  @doc "An ID like Phantom's, which starts with the time, and ends with `ending`."
  def id(seconds_ago, ending) do
    ms = System.system_time(:millisecond) - seconds_ago * 1_000
    <<high::binary-8, low::binary-4>> = ms |> Integer.to_string(16) |> String.pad_leading(12, "0")
    String.downcase("#{high}-#{low}-7000-8000-0000") <> ending
  end

  def start(id, client \\ %{"name" => "acme-support", "version" => "2.3.0"}) do
    meta = %{client_info: client, client_capabilities: %{}, protocol_version: "2025-11-25"}
    :ok = SessionMeta.put(id, meta)
    id
  end

  @doc "Opens the session's stream in a process of its own, until it's killed."
  def open_stream(id, meta \\ %{}) do
    caller = self()

    pid =
      spawn(fn ->
        :ok = Tracker.track_session(self(), id, meta)
        send(caller, {:streaming, self()})
        Process.sleep(:infinity)
      end)

    receive do
      {:streaming, ^pid} -> pid
    end
  end

  def clear, do: Enum.each(SessionMeta.list(), fn {id, _meta} -> SessionMeta.delete(id) end)
end
