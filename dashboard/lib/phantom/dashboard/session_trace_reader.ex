defmodule Phantom.Dashboard.SessionTraceReader do
  @moduledoc false
  # Reads the calls of one session, or of one trace, from the history, for the Session trace
  # page.

  import Phantom.Dashboard.HistoryReader, only: [check_sorts: 2, given: 1]

  alias Phantom.Dashboard.CallDetail
  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.SessionIds
  alias Phantom.Dashboard.SessionReader

  @page 20

  @columns %{calls: ~w[received_at name outcome duration node trace span]}

  @doc """
  The first 20 calls, on the node picked or on `"all"`, as `sorts` has them. With `after`, the
  `:cursor` of another read in that sort, the 20 that come after the ones it had, and
  `:skipped` is how many come before. By when they were received, in either direction, they're
  the latest 20, and then the ones before those.

  `find` has an `:id`, and the `:scopes` it can be read in, or is nil for none. An ID can
  match in several, so only the first that has any is read, and the rest are in `:others`:

    * `:session` - the whole ID of a session.
    * `:trace` - a trace ID.
    * `:ending` - the last 8 characters of a session's ID.
    * `:trace_ending` - the last 8 of a trace's.
    * `:caller` - who called, as `HistoryReader.caller/1` has its ID.

  An ending can be that of several, which `:several` counts, and then none is read.
  """
  def read(%{"nodes" => [picked], "find" => find, "after" => cursor, "sorts" => sorts}, opts) do
    with :ok <- check_sorts(sorts, @columns), do: read(picked, find, cursor, sorts, opts)
  end

  defp read(picked, find, cursor, sorts, opts) do
    {answers, errors} =
      HistoryReader.read(picked, __MODULE__, [find, cursor, sorts.calls], opts)

    scopes = if find, do: find.scopes, else: []
    {scope, others} = scopes |> Enum.filter(&matches?(answers, &1)) |> List.pop_at(0)

    found = found(answers, scope, sorts.calls)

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
       sorts: sorts,
       histories: HistoryReader.histories(answers),
       find: find,
       scope: scope,
       others: others
     })}
  end

  defp matches?(answers, scope) do
    Enum.any?(answers, fn {_node, answer} -> answer.found[scope].ids != [] end)
  end

  defp found(_answers, nil, _sort) do
    %{
      calls: [],
      cursor: nil,
      total: 0,
      skipped: 0,
      several: nil,
      session: nil,
      caller: nil,
      trace_id: nil
    }
  end

  defp found(answers, scope, sort) do
    found = for {node, answer} <- answers, do: {node, answer.found[scope]}
    ids = found |> Enum.flat_map(fn {_node, found} -> found.ids end) |> Enum.uniq()
    several = if length(ids) > 1, do: length(ids)
    found = if several, do: [], else: found
    known = Enum.flat_map(found, fn {_node, found} -> found.sessions end)

    calls =
      for({node, %{calls: calls}} <- found, call <- calls, do: Map.put(call, :node, node))
      |> Enum.sort(&first?(&1.position, &2.position, sort))
      |> Enum.take(@page)

    %{
      calls: if(sort == {"received_at", :asc}, do: Enum.reverse(calls), else: calls),
      cursor: if(calls != [], do: List.last(calls).position),
      total: found |> Enum.map(fn {_node, found} -> found.total end) |> Enum.sum(),
      skipped: found |> Enum.map(fn {_node, found} -> found.skipped end) |> Enum.sum(),
      several: several,
      session: session(known),
      caller: Enum.find_value(found, fn {_node, found} -> found.caller end),
      trace_id: if(scope in [:trace, :trace_ending] and !several, do: hd(ids))
    }
  end

  # Whether a call comes before another, by the `position/2` of each. One without a value is
  # last either way, and those with the same are in the order they were received.
  defp first?({same, one}, {same, other}, _sort), do: one < other
  defp first?({nil, _one}, _other, _sort), do: false
  defp first?(_one, {nil, _other}, _sort), do: true
  defp first?({one, _}, {other, _}, {"received_at", _direction}), do: one > other
  defp first?({one, _}, {other, _}, {_by, :asc}), do: one < other
  defp first?({one, _}, {other, _}, {_by, :desc}), do: one > other

  defp session([]), do: nil

  # Without its ID, which gives access to it.
  defp session([%{id: id} | _] = known) do
    last = Enum.max_by(known, & &1.last_at)

    %{
      client: last.client || Enum.find_value(known, & &1.client),
      protocol: last.protocol || Enum.find_value(known, & &1.protocol),
      started_at: SessionReader.started_at(id)
    }
  end

  ## On each node

  @doc false
  def on_node(find, cursor, sort) do
    {all, history} = calls()

    found =
      if find,
        do: Map.new(find.scopes, &{&1, in_scope(&1, find.id, all, cursor, sort)}),
        else: %{}

    %{found: found, history: history}
  end

  defp in_scope(scope, id, all, cursor, sort) do
    calls = Enum.filter(all, &call?(scope, &1, id))

    left =
      for call <- calls,
          position = position(call, sort),
          cursor == nil or first?(cursor, position, sort),
          do: {position, call}

    sessions = sessions(scope, calls)

    %{
      calls:
        left
        |> Enum.sort(fn {one, _call}, {other, _other} -> first?(one, other, sort) end)
        |> Enum.take(@page)
        |> Enum.map(fn {position, call} ->
          call
          |> CallReader.detail()
          |> Map.merge(%{position: position, received_at: received_at(call)})
        end),
      total: length(calls),
      skipped: length(calls) - length(left),
      sessions: sessions,
      caller: if(scope == :caller and calls != [], do: HistoryReader.caller(hd(calls)).name),
      ids: Enum.uniq(Enum.map(sessions, & &1.id) ++ traces(scope, calls) ++ callers(scope, calls))
    }
  end

  defp call?(:caller, call, id), do: HistoryReader.caller(call).id == id
  defp call?(:trace, call, id), do: call[:trace_id] == String.downcase(id)

  defp call?(:trace_ending, %{trace_id: "" <> trace_id}, id),
    do: String.downcase(HistoryReader.end_of_id(trace_id)) == String.downcase(id)

  defp call?(:trace_ending, _call, _id), do: false

  defp call?(scope, call, id), do: session?(scope, call[:session_id], id)

  defp session?(_scope, nil, _id), do: false
  defp session?(:session, session_id, id), do: session_id == id
  defp session?(:ending, session_id, id), do: HistoryReader.end_of_id(session_id) == id

  # Where a call is among the others: what it's sorted by, and its key.
  defp position(call, {by, _direction}), do: {value(by, call), key(call)}

  defp value("received_at", call), do: key(call)

  # As the page has it, since a name can be megabytes.
  defp value("name", call) do
    %{name: name, method: method} = CallReader.what_happened(call)
    given(name || method)
  end

  defp value("outcome", call), do: call |> CallReader.what_happened() |> CallDetail.outcome()
  defp value("duration", call), do: call[:duration_us]
  defp value("node", _call), do: to_string(node())
  defp value("trace", call), do: call[:trace_id]
  defp value("span", call), do: call[:span_id]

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

  defp callers(:caller, [call | _]), do: [HistoryReader.caller(call).id]
  defp callers(_scope, _calls), do: []

  defp sessions(scope, _calls) when scope in [:trace, :trace_ending, :caller], do: []

  defp sessions(_scope, calls) do
    calls
    |> Enum.uniq_by(& &1.session_id)
    |> Enum.map(fn last ->
      %{
        id: last.session_id,
        client: HistoryReader.client(last[:client_name], last[:client_version]),
        protocol: HistoryReader.cut(last[:protocol_version]),
        last_at: last.at
      }
    end)
  end
end
