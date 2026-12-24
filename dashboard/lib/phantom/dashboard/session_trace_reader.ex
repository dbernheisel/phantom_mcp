defmodule Phantom.Dashboard.SessionTraceReader do
  @moduledoc false
  # Reads the calls of one session, or of one trace, for the Session trace page.
  #
  # The history has the calls. Whether the session is live, and which process has its
  # stream, are in Phantom's own lists, as on Sessions.

  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Dashboard.SessionReader
  alias Phantom.SessionMeta
  alias Phantom.Tracker

  @doc """
  The latest `limit` calls, on the node picked or on `"all"`, in the order they were
  received. `find` is a trace ID, a session's ID or its last 8 characters, or nil for none.
  """
  def read(%{"nodes" => [picked], "find" => find, "limit" => limit}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [find, limit], opts)

    calls =
      for({node, answer} <- answers, call <- answer.calls, do: Map.put(call, :node, node))
      |> Enum.sort_by(& &1.received_at)
      |> Enum.take(-limit)

    total = answers |> Enum.map(fn {_node, answer} -> answer.total end) |> Enum.sum()
    known = Enum.flat_map(answers, fn {_node, answer} -> answer.sessions end)

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       histories: HistoryReader.histories(answers),
       find: find,
       limit: limit,
       calls: calls,
       total: total,
       sessions: known |> Enum.uniq_by(& &1.id) |> length(),
       session: session(known)
     }}
  end

  # Without its ID, which gives access to it.
  defp session([%{id: id} | _] = known) do
    if Enum.all?(known, &(&1.id == id)) do
      last = Enum.max_by(known, & &1.last_at)

      %{
        client: last.client || Enum.find_value(known, & &1.client),
        protocol: last.protocol || Enum.find_value(known, & &1.protocol),
        started_at: SessionReader.started_at(id),
        stream: Enum.find_value(known, & &1.stream)
      }
    end
  end

  defp session([]), do: nil

  ## On each node

  @doc false
  def on_node(nil, _limit) do
    {_calls, history} = calls()
    %{calls: [], total: 0, sessions: [], history: history}
  end

  def on_node(find, limit) do
    {all, history} = calls()
    trace_id = String.downcase(find)
    of_session = Enum.filter(all, &session?(&1[:session_id], find))
    of_trace = Enum.filter(all, &(&1[:trace_id] == trace_id))
    calls = Enum.uniq(of_session ++ of_trace)

    %{
      calls:
        calls
        |> Enum.map(&{received_at(&1), &1})
        |> Enum.sort_by(fn {at, _call} -> at end, :desc)
        |> Enum.take(limit)
        |> Enum.map(fn {at, call} -> call |> CallReader.detail() |> Map.put(:received_at, at) end),
      total: length(calls),
      sessions: called(of_session) ++ live(find) ++ streaming(find),
      history: history
    }
  end

  # Each kind has a bound of its own, so one can be full, or go back further, alone.
  defp calls do
    %{calls: calls, history: history} = HistoryReader.on_node()
    requests = History.list(kind: :request)
    oldest_at = requests |> Enum.map(& &1.at) |> Enum.min(fn -> nil end)

    # A number is less than nil.
    oldest_at = min(oldest_at, history.oldest_at)
    full = history.full or length(requests) >= History.max_entries()
    {calls ++ requests, %{history | oldest_at: oldest_at, full: full}}
  end

  defp session?(nil, _find), do: false

  defp session?(id, find),
    do: id == find or (byte_size(find) == 8 and HistoryReader.end_of_id(id) == find)

  # The history has when a call was answered.
  defp received_at(call), do: call.at - (call[:duration_us] || 0)

  defp called(calls) do
    calls
    |> Enum.uniq_by(& &1.session_id)
    |> Enum.map(fn last ->
      known(last.session_id, %{
        client: HistoryReader.client(last[:client_name], last[:client_version]),
        protocol: HistoryReader.cut(last[:protocol_version]),
        last_at: last.at
      })
    end)
  end

  defp live(find) do
    for {id, meta} <- SessionMeta.list(), session?(id, find) do
      %{name: name, version: version, protocol: protocol} = SessionReader.client(meta)
      known(id, %{client: HistoryReader.client(name, version), protocol: protocol})
    end
  end

  # Every node has the list of all of them.
  defp streaming(find) do
    for {id, %{pid: pid}} <- Tracker.list_sessions(), session?(id, find) do
      process = pid |> inspect() |> ProcessReader.local_pid()
      known(id, %{stream: %{node: to_string(node(pid)), process: process}})
    end
  end

  defp known(id, facts),
    do: Map.merge(%{id: id, client: nil, protocol: nil, last_at: 0, stream: nil}, facts)
end
