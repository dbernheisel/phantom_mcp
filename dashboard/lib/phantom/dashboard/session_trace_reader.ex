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
  alias Phantom.Dashboard.SessionIds
  alias Phantom.Dashboard.SessionReader
  alias Phantom.SessionMeta
  alias Phantom.Tracker

  @page 20

  @doc """
  The latest 20 calls, on the node picked or on `"all"`, in the order they were received.
  With `before`, a call's `:key`, the latest that were received before that one.

  `find` has an `:id`, and the `:scopes` it can be read in, or is nil for none. An ID can
  match in several, so only the first that has any is read, and the rest are in `:others`:

    * `:session` - the whole ID of a session.
    * `:trace` - a trace ID.
    * `:ending` - the last 8 characters of a session's ID.
    * `:trace_ending` - the last 8 of a trace's.

  An ending can be that of several, which `:several` counts, and then none is read.
  """
  def read(%{"nodes" => [picked], "find" => find, "before" => before}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [find, before], opts)
    scopes = if find, do: find.scopes, else: []
    {scope, others} = scopes |> Enum.filter(&matches?(answers, &1)) |> List.pop_at(0)

    found = found(answers, scope)

    # The trace's own ID is hidden as those of its calls are.
    [%{trace_id: trace_id} | calls] =
      SessionIds.hide([%{trace_id: found.trace_id} | found.calls], opts)

    {:ok,
     Map.merge(found, %{
       trace_id: trace_id,
       calls: calls,
       picked: picked,
       notes: [],
       errors: errors,
       histories: HistoryReader.histories(answers),
       find: find,
       scope: scope,
       others: others
     })}
  end

  defp matches?(answers, scope) do
    Enum.any?(answers, fn {_node, answer} -> answer.found[scope].ids != [] end)
  end

  defp found(_answers, nil),
    do: %{calls: [], total: 0, later: 0, several: nil, session: nil, trace_id: nil}

  defp found(answers, scope) do
    found = for {node, answer} <- answers, do: {node, answer.found[scope]}
    ids = found |> Enum.flat_map(fn {_node, found} -> found.ids end) |> Enum.uniq()
    several = if length(ids) > 1, do: length(ids)
    found = if several, do: [], else: found
    known = Enum.flat_map(found, fn {_node, found} -> found.sessions end)

    %{
      calls:
        for({node, %{calls: calls}} <- found, call <- calls, do: Map.put(call, :node, node))
        |> Enum.sort_by(& &1.key)
        |> Enum.take(-@page),
      total: found |> Enum.map(fn {_node, found} -> found.total end) |> Enum.sum(),
      later: found |> Enum.map(fn {_node, found} -> found.later end) |> Enum.sum(),
      several: several,
      session: session(known),
      trace_id: if(scope in [:trace, :trace_ending] and !several, do: hd(ids))
    }
  end

  defp session([]), do: nil

  # Without its ID, which gives access to it.
  defp session([%{id: id} | _] = known) do
    last = Enum.max_by(known, & &1.last_at)

    %{
      client: last.client || Enum.find_value(known, & &1.client),
      protocol: last.protocol || Enum.find_value(known, & &1.protocol),
      started_at: SessionReader.started_at(id),
      stream: Enum.find_value(known, & &1.stream)
    }
  end

  ## On each node

  @doc false
  def on_node(find, before) do
    {all, history} = calls()

    found =
      if find, do: Map.new(find.scopes, &{&1, in_scope(&1, find.id, all, before)}), else: %{}

    %{found: found, history: history}
  end

  defp in_scope(scope, id, all, before) do
    calls = Enum.filter(all, &call?(scope, &1, id))
    keyed = Enum.map(calls, &{key(&1), &1})
    earlier = Enum.filter(keyed, fn {key, _call} -> before == nil or key < before end)
    sessions = sessions(scope, id, calls)

    %{
      calls:
        earlier
        |> Enum.sort_by(fn {key, _call} -> key end, :desc)
        |> Enum.take(@page)
        |> Enum.map(fn {key, call} ->
          call |> CallReader.detail() |> Map.merge(%{key: key, received_at: received_at(call)})
        end),
      total: length(calls),
      later: length(keyed) - length(earlier),
      sessions: sessions,
      ids: Enum.uniq(Enum.map(sessions, & &1.id) ++ traces(scope, calls))
    }
  end

  defp call?(:trace, call, id), do: call[:trace_id] == String.downcase(id)

  defp call?(:trace_ending, %{trace_id: "" <> trace_id}, id),
    do: String.downcase(HistoryReader.end_of_id(trace_id)) == String.downcase(id)

  defp call?(:trace_ending, _call, _id), do: false

  defp call?(scope, call, id), do: session?(scope, call[:session_id], id)

  defp session?(_scope, nil, _id), do: false
  defp session?(:session, session_id, id), do: session_id == id
  defp session?(:ending, session_id, id), do: HistoryReader.end_of_id(session_id) == id

  # Their order over all nodes, which a call that comes in later doesn't change. Requests can
  # be received at once, and share OpenTelemetry's span.
  defp key(call), do: {received_at(call), to_string(node()), call[:seq]}

  # The history has when a call was answered.
  defp received_at(call), do: call.at - (call[:duration_us] || 0)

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

  defp traces(scope, calls) when scope in [:trace, :trace_ending],
    do: Enum.map(calls, & &1.trace_id)

  defp traces(_scope, _calls), do: []

  defp sessions(scope, _id, _calls) when scope in [:trace, :trace_ending], do: []

  defp sessions(scope, id, calls),
    do: called(calls) ++ live(&session?(scope, &1, id)) ++ streaming(&session?(scope, &1, id))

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

  defp live(session?) do
    for {id, meta} <- SessionMeta.list(), session?.(id) do
      %{name: name, version: version, protocol: protocol} = SessionReader.client(meta)
      known(id, %{client: HistoryReader.client(name, version), protocol: protocol})
    end
  end

  # Every node has the list of all of them.
  defp streaming(session?) do
    for {id, %{pid: pid}} <- Tracker.list_sessions(), session?.(id) do
      process = pid |> inspect() |> ProcessReader.local_pid()
      known(id, %{stream: %{node: to_string(node(pid)), process: process}})
    end
  end

  defp known(id, facts),
    do: Map.merge(%{id: id, client: nil, protocol: nil, last_at: 0, stream: nil}, facts)
end
