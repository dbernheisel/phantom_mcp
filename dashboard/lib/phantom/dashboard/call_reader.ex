defmodule Phantom.Dashboard.CallReader do
  @moduledoc false
  # Reads the calls in each node's history for the Calls page.
  #
  # Each node adds up its own and sends only the failures to show, as an entry can
  # hold a request of megabytes. Durations are sent whole, since percentiles can't be
  # added up.

  import Phantom.Dashboard.Components, only: [sort_rows: 3]

  import Phantom.Dashboard.HistoryReader,
    only: [caller: 1, check_sorts: 2, client: 2, cut: 1, cut: 2, end_of_session: 1, given: 1]

  alias Phantom.Dashboard.CallDetail
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.SessionIds

  # A client can send any name, and a request as large as the host's parser allows.
  @max_text_bytes 200
  @end_bytes 80
  @max_request_bytes 10_000
  @max_callers 100

  @failures HistoryReader.failures()

  @columns %{
    rows: ~w[name calls failed jsonrpc_error tool_error exception p50 p95 p99 last_failure],
    failures: ~w[at kind name what node]
  }

  @doc """
  The calls of the node picked, or of `"all"`, by method and name. It has the first
  `limit` failures whose outcome is `kind`, or of every kind for `"all"`. Its `rows` and
  its `failures` are each sorted as `sorts` says. With the `caller` of one of its `callers`,
  by `id`, the rest is of that caller's calls only.
  """
  def read(
        %{"nodes" => [picked], "kind" => kind, "limit" => limit, "sorts" => sorts} = args,
        opts
      ) do
    with :ok <- check_sorts(sorts, @columns) do
      caller = args["caller"]
      args = [kind, limit, sorts.failures, caller]
      {answers, errors} = HistoryReader.read(picked, __MODULE__, args, opts)
      read = add_up(answers, limit, sorts, errors)
      failures = SessionIds.hide(read.failures, opts)
      shown = %{kind: kind, limit: limit, sorts: sorts, caller: caller, failures: failures}
      {:ok, Map.merge(read, shown)}
    end
  end

  defp add_up(answers, limit, sorts, errors) do
    rows =
      answers
      |> Enum.flat_map(fn {_node, answer} -> answer.rows end)
      |> Enum.group_by(& &1.id)
      |> Enum.map(fn {_call, rows} -> rows |> Enum.reduce(&merge_rows/2) |> summarize() end)
      |> Enum.sort_by(&{-(&1.error_rate || 0), -&1.calls, &1.name, &1.method})
      |> sort_rows(sorts.rows, value(sorts.rows))

    failures =
      for {node, answer} <- answers,
          failure <- answer.failures,
          do: Map.put(failure, :node, node)

    %{
      rows: rows,
      callers: callers(for {_node, answer} <- answers, caller <- answer.callers, do: caller),
      notes: [],
      errors: errors,
      total: sum(rows, & &1.calls),
      failed: Map.new(@failures, fn kind -> {kind, sum(rows, &count(&1, kind))} end),
      failures:
        failures
        |> Enum.sort_by(& &1.at, :desc)
        |> sort_rows(sorts.failures, failure_value(sorts.failures))
        |> Enum.take(limit),
      histories: HistoryReader.histories(answers)
    }
  end

  # The ones that call most.
  defp callers(callers) do
    callers
    |> Enum.group_by(& &1.id)
    |> Enum.map(fn {_id, [caller | _] = same} -> %{caller | calls: sum(same, & &1.calls)} end)
    |> Enum.sort_by(&{-&1.calls, &1.name})
    |> Enum.take(@max_callers)
  end

  defp value({"name", _direction}), do: &given(&1.name || &1.method)
  defp value({"calls", _direction}), do: & &1.calls
  # None failed of the ones that weren't answered yet either.
  defp value({"failed", _direction}), do: &(&1.error_rate || 0)
  defp value({"jsonrpc_error", _direction}), do: &some(&1.failed.jsonrpc_error)
  defp value({"tool_error", _direction}), do: &some(&1.failed.tool_error)
  defp value({"exception", _direction}), do: &some(&1.failed.exception)
  defp value({"p50", _direction}), do: & &1.p50
  defp value({"p95", _direction}), do: & &1.p95
  defp value({"p99", _direction}), do: & &1.p99
  defp value({"last_failure", _direction}), do: &(&1.last_failure && &1.last_failure.at)

  # The page has a dash in place of 0.
  defp some(0), do: nil
  defp some(failed), do: failed

  defp failure_value({"at", _direction}), do: & &1.at
  # The outcomes are in the order of the page's names of them.
  defp failure_value({"kind", _direction}), do: & &1.outcome
  defp failure_value({"name", _direction}), do: &given(&1.name || &1.method)
  defp failure_value({"what", _direction}), do: &what/1
  # On the node itself they all have the same.
  defp failure_value({"node", _direction}), do: & &1[:node]

  # A tool's errors are by size.
  defp what(%{outcome: :exception, error_class: class}), do: class && {class, 0}
  defp what(%{outcome: :tool_error} = failure), do: {"The tool", failure.response_size || 0}
  defp what(failure), do: {CallDetail.in_short(failure), 0}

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

  defp summarize(row) do
    durations = Enum.sort(row.durations)

    row
    |> Map.drop([:id, :outcomes, :durations])
    |> Map.merge(%{
      asked: count(row, :input_required),
      failed: Map.new(@failures, &{&1, count(row, &1)}),
      error_rate: HistoryReader.error_rate(row.outcomes),
      p50: HistoryReader.percentile(durations, 50),
      p95: HistoryReader.percentile(durations, 95),
      p99: HistoryReader.percentile(durations, 99)
    })
  end

  defp count(%{outcomes: outcomes}, outcome), do: Map.get(outcomes, outcome, 0)
  defp count(%{failed: failed}, outcome), do: Map.fetch!(failed, outcome)

  @doc false
  # Called on each node.
  def on_node(kind, limit, sort, caller) do
    %{calls: all, history: history} = HistoryReader.on_node()
    by_caller = Enum.group_by(all, &caller/1)

    calls =
      if caller,
        do: Enum.find_value(by_caller, [], fn {%{id: id}, calls} -> id == caller && calls end),
        else: all

    %{
      callers: for({caller, calls} <- by_caller, do: Map.put(caller, :calls, length(calls))),
      rows: rows(calls),
      failures:
        calls
        |> Enum.filter(&(failed?(&1) and kind in ["all", to_string(&1.outcome)]))
        |> Enum.map(&{what_happened(&1), &1})
        |> sort_rows(sort, fn {failure, _entry} -> failure_value(sort).(failure) end)
        |> Enum.take(limit)
        |> Enum.map(fn {_failure, entry} -> detail(entry) end),
      history: history
    }
  end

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

  @doc "What a call is and how it ended, from its entry on this node."
  def what_happened(entry) do
    %{
      at: entry.at,
      method: entry.method,
      name: cut_middle(entry[:name]),
      outcome: entry[:outcome],
      error_code: entry[:error_code],
      error_class: entry[:error_class],
      error_message: cut(entry[:error_message]),
      response_size: entry[:response_size],
      task_status: entry[:task_status]
    }
  end

  @doc "What a page shows of a call, from its entry on this node."
  def detail(entry) do
    entry
    |> what_happened()
    |> Map.merge(%{
      id: "#{:erlang.phash2({node(), entry})}",
      duration_us: entry[:duration_us],
      error_message: entry[:error_message],
      client: client(entry[:client_name], entry[:client_version]),
      caller: if(given(entry[:client_name]) || given(entry[:principal]), do: caller(entry)),
      session: end_of_session(entry),
      trace_id: entry[:trace_id],
      trace_origin: entry[:trace_origin],
      span_id: entry[:span_id],
      parent_span_id: entry[:parent_span_id],
      request: entry[:params] && request(entry.params),
      request_size: entry[:request_size],
      stacktrace: Enum.map(entry[:stacktrace] || [], &frame/1)
    })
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

  # Long names are mostly resources' templates, which differ at the end.
  defp cut_middle(name) when is_binary(name) and byte_size(name) > @max_text_bytes do
    ending = String.byte_slice(name, byte_size(name) - @end_bytes, @end_bytes)
    cut(name, @max_text_bytes - @end_bytes) <> ending
  end

  defp cut_middle(name), do: name
end
