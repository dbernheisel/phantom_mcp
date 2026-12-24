defmodule Phantom.Dashboard.CallReader do
  @moduledoc false
  # Reads the calls in each node's history for the Calls page.
  #
  # Each node adds up its own and sends only the failures to show, as an entry can
  # hold a request of megabytes. Durations are sent whole, since percentiles can't be
  # added up.

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Request

  @timeout to_timeout(second: 5)

  # A client can send any name, and a request as large as the host's parser allows.
  @max_text_bytes 200
  @end_bytes 80
  @max_request_bytes 10_000

  @failures [:jsonrpc_error, :tool_error, :exception]

  @doc """
  The calls of the node picked, or of `"all"`, by method and name. It has the latest
  `limit` failures whose outcome is `kind`, or of every kind for `"all"`.
  """
  def read(%{"nodes" => [picked], "kind" => kind, "limit" => limit}, opts) do
    {nodes, errors} = resolve(picked)
    timeout = Keyword.get(opts, :timeout, @timeout)
    results = :erpc.multicall(nodes, __MODULE__, :on_node, [kind, limit], timeout)
    answers = for {node, {:ok, answer}} <- Enum.zip(nodes, results), do: {to_string(node), answer}

    failed =
      for {node, {class, reason}} when class != :ok <- Enum.zip(nodes, results),
          do: %{node: to_string(node), error: error(class, reason)}

    {:ok, answers |> add_up(limit, errors ++ failed) |> Map.merge(%{kind: kind, limit: limit})}
  end

  defp resolve("all"), do: {[node() | Node.list()], []}

  defp resolve(name) do
    case Enum.find([node() | Node.list()], &(to_string(&1) == name)) do
      nil -> {[], [%{node: name, error: "not connected"}]}
      node -> {[node], []}
    end
  end

  defp error(:error, {:erpc, :noconnection}), do: "not connected"
  defp error(:error, {:erpc, reason}), do: to_string(reason)

  defp error(:error, {:exception, :undef, [{__MODULE__, :on_node, _args, _location} | _]}),
    do: "doesn't run this version of phantom_mcp_dashboard"

  # An exception's text can hold what a store was given.
  defp error(:error, {:exception, reason, stacktrace}),
    do: "couldn't read its history: #{Capture.error_class(:error, reason, stacktrace)}"

  defp error(class, _reason), do: "couldn't read its history: #{class}"

  defp add_up(answers, limit, errors) do
    rows =
      answers
      |> Enum.flat_map(fn {_node, answer} -> answer.rows end)
      |> Enum.group_by(& &1.id)
      |> Enum.map(fn {_call, rows} -> rows |> Enum.reduce(&merge_rows/2) |> summarize() end)
      |> Enum.sort_by(&{-(&1.error_rate || 0), -&1.calls, &1.name, &1.method})

    failures = for {node, answer} <- answers, failure <- answer.failures, do: {node, failure}

    %{
      rows: rows,
      notes: [],
      errors: errors,
      total: sum(rows, & &1.calls),
      failed: Map.new(@failures, fn kind -> {kind, sum(rows, &count(&1, kind))} end),
      failures:
        failures
        |> Enum.sort_by(fn {_node, failure} -> failure.at end, :desc)
        |> Enum.take(limit)
        |> Enum.map(fn {node, failure} -> Map.put(failure, :node, node) end),
      histories: for({node, answer} <- answers, do: Map.put(answer.history, :node, node))
    }
  end

  defp sum(rows, fun), do: rows |> Enum.map(fun) |> Enum.sum()

  defp merge_rows(one, other) do
    %{
      one
      | calls: one.calls + other.calls,
        outcomes: Map.merge(one.outcomes, other.outcomes, fn _outcome, a, b -> a + b end),
        durations: one.durations ++ other.durations,
        last_failure: latest(one.last_failure, other.last_failure),
        elicited: one.elicited or other.elicited
    }
  end

  defp latest(nil, failure), do: failure
  defp latest(failure, nil), do: failure
  defp latest(one, other), do: Enum.max_by([one, other], & &1.at)

  # A call that asked the client a question isn't answered yet, so it's in neither
  # part of the rate.
  defp summarize(row) do
    asked = count(row, :input_required)
    failed = sum(@failures, &count(row, &1))
    durations = Enum.sort(row.durations)

    row
    |> Map.drop([:id, :outcomes, :durations])
    |> Map.merge(%{
      asked: asked,
      failed: Map.new(@failures, &{&1, count(row, &1)}),
      error_rate: if(row.calls > asked, do: failed / (row.calls - asked)),
      p50: percentile(durations, 50, 1),
      p95: percentile(durations, 95, 20),
      p99: percentile(durations, 99, 100)
    })
  end

  defp count(%{outcomes: outcomes}, outcome), do: Map.get(outcomes, outcome, 0)
  defp count(%{failed: failed}, outcome), do: Map.fetch!(failed, outcome)

  # With fewer calls than `needed`, one slow call would read as a trend.
  defp percentile(sorted, percent, needed) do
    calls = length(sorted)
    if calls >= needed, do: Enum.at(sorted, ceil(calls * percent / 100) - 1)
  end

  @doc false
  # Called on each node.
  def on_node(kind, limit) do
    entries = Enum.sort_by(History.list(), & &1.at, :desc)
    calls = Enum.filter(entries, &(&1.method in Capture.calls()))

    %{
      rows: rows(calls),
      failures:
        calls
        |> Enum.filter(&(failed?(&1) and kind in ["all", to_string(&1.outcome)]))
        |> Enum.take(limit)
        |> Enum.map(&failure/1),
      history: %{
        oldest_at: oldest_at(entries),
        full: length(entries) >= History.max_entries(),
        recording_since: Capture.recording_since()
      }
    }
  end

  defp oldest_at([]), do: nil
  defp oldest_at(entries), do: List.last(entries).at

  defp failed?(entry), do: entry[:outcome] in @failures

  defp rows(calls) do
    asked = Enum.filter(calls, &(&1[:outcome] == :input_required))
    elicited = elicited(asked)

    calls
    |> Enum.group_by(&{&1.method, &1[:name]})
    |> Enum.map(fn {{method, name} = call, calls} ->
      last_failure = Enum.find(calls, &failed?/1)

      %{
        # In place of the whole name, which can be megabytes.
        id: :crypto.hash(:sha256, :erlang.term_to_binary(call)),
        method: method,
        name: cut_middle(name),
        calls: length(calls),
        outcomes: Enum.frequencies_by(calls, & &1[:outcome]),
        durations: for(%{duration_us: us} when is_integer(us) <- calls, do: us),
        last_failure: last_failure && what_happened(last_failure),
        elicited: Enum.any?(calls, &MapSet.member?(elicited, question(&1)))
      }
    end)
  end

  # The questions these calls asked that were recorded too, which one that a handler
  # doesn't wait for isn't.
  defp elicited([]), do: MapSet.new()

  defp elicited(asked) do
    recorded = MapSet.new(History.elicitations(), &question/1)
    asked |> MapSet.new(&question/1) |> MapSet.intersection(recorded)
  end

  defp question(entry), do: {entry[:name], entry[:trace_id]}

  defp what_happened(entry) do
    %{
      at: entry.at,
      outcome: entry.outcome,
      error_code: entry[:error_code],
      error_class: entry[:error_class],
      response_size: entry[:response_size]
    }
  end

  defp failure(entry) do
    entry
    |> what_happened()
    |> Map.merge(%{
      id: "#{:erlang.phash2({node(), entry})}",
      method: entry.method,
      name: cut_middle(entry[:name]),
      duration_us: entry[:duration_us],
      client: client(entry[:client_name], entry[:client_version]),
      session: session(entry),
      trace_id: entry[:trace_id],
      trace_origin: entry[:trace_origin],
      request: entry[:params] && request(entry.params),
      request_size: entry[:request_size],
      stacktrace: Enum.map(entry[:stacktrace] || [], &frame/1)
    })
  end

  defp client(nil, _version), do: nil
  defp client(name, version), do: cut(String.trim("#{name} #{version}"), @max_text_bytes)

  # Whoever has a session's whole ID can use it. Without sessions, each request has
  # an ID of its own.
  defp session(entry) do
    cond do
      Request.modern?(entry[:protocol_version]) -> :none
      id = entry[:session_id] -> String.slice(id, -8, 8)
      true -> nil
    end
  end

  # Without the application's version, which can be another since.
  defp frame(%{module: module, function: function, arity: arity} = frame) do
    app = Application.get_application(module)
    location = Exception.format_file_line(frame[:file], frame[:line], " ")
    "#{app && "(#{app}) "}#{location}#{Exception.format_mfa(module, function, arity)}"
  end

  defp request(params) do
    {json, _bytes_left} = write({[], @max_request_bytes + 1}, params, "\n")
    json |> IO.iodata_to_binary() |> cut(@max_request_bytes)
  end

  # As JSON with each value on a line of its own, and a call's name first. It stops at
  # the limit, not after: indented, a deeply nested request is far larger than it was.
  defp write({_json, bytes_left} = written, _value, _indent) when bytes_left <= 0, do: written

  defp write(written, {key, value}, indent),
    do: written |> put([JSON.encode!(key), ": "]) |> write(value, indent)

  defp write(written, %{} = map, indent) when map_size(map) > 0 and not is_struct(map) do
    fields = Enum.sort_by(map, fn {key, _value} -> {key != "name", key} end)
    write_each(written, "{", fields, "}", indent)
  end

  defp write(written, [_ | _] = list, indent), do: write_each(written, "[", list, "]", indent)
  defp write(written, value, _indent), do: put(written, JSON.encode!(value))

  defp write_each(written, open, values, close, indent) do
    deeper = indent <> "  "

    {written, _separator} =
      Enum.reduce_while(values, {written, open}, fn
        _value, {{_json, bytes_left}, _separator} = full when bytes_left <= 0 ->
          {:halt, full}

        value, {written, separator} ->
          {:cont, {written |> put([separator, deeper]) |> write(value, deeper), ","}}
      end)

    put(written, [indent, close])
  end

  defp put({_json, bytes_left} = written, _text) when bytes_left <= 0, do: written
  defp put({json, bytes_left}, text), do: {[json, text], bytes_left - IO.iodata_length(text)}

  # Copied, as a part of a string keeps all of it in memory.
  defp cut(text, max_bytes) when is_binary(text) and byte_size(text) > max_bytes,
    do: :binary.copy(String.byte_slice(text, 0, max_bytes)) <> "…"

  defp cut(text, _max_bytes), do: text

  # Long names are mostly resources' templates, which differ at the end.
  defp cut_middle(name) when is_binary(name) and byte_size(name) > @max_text_bytes do
    ending = String.byte_slice(name, byte_size(name) - @end_bytes, @end_bytes)
    cut(name, @max_text_bytes - @end_bytes) <> ending
  end

  defp cut_middle(name), do: name
end
