defmodule Phantom.Tools.Runtime.CallLatency do
  @moduledoc false

  # Times the messages one GenServer handles, in the trace session that
  # `Phantom.Tools.Runtime.Trace.run/4` opened. A message waits from the moment
  # it reaches the mailbox (its `receive` trace, stamped on arrival) until its
  # callback starts (`call` trace), and is handled until the callback returns
  # into gen_server (`return_to`). Callbacks are traced with `arity`, so their
  # arguments, the state among them, are never copied into a trace message;
  # handle_call's match spec passes on its reply tag alone. The tag pairs each
  # call with its callback; casts and other messages pair in arrival order, as
  # gen_server takes them. Received messages are cut to their kind on arrival.
  #
  # Messages queued before the trace began have no arrival time: their
  # callbacks count as busy time only.

  alias Phantom.Tools.Runtime.Trace

  @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2]
  @flags [:receive, :call, :return_to, :arity, :monotonic_timestamp]

  # From is {pid, tag}: only the tag leaves the trace.
  @call_spec [{[:_, {:_, :"$1"}, :_], [], [{:message, {{:tag, :"$1"}}}]}]

  defstruct [
    :started_at,
    :queued_before,
    :backlog,
    :current,
    calls: %{},
    casts: :queue.new(),
    infos: :queue.new(),
    samples: %{},
    callers: %{},
    busy: 0,
    handled: 0,
    unmatched: 0,
    events: 0
  ]

  def trace(session, %{pid: pid, module: module, limit: limit}, window_ms, max_events) do
    for {function, arity} <- @callbacks, function_exported?(module, function, arity) do
      :trace.function(session, {module, function, arity}, spec(function), [:local])
    end

    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, queued} ->
        state = %__MODULE__{started_at: now(), queued_before: queued, backlog: queued}
        :trace.process(session, pid, true, @flags)
        deadline = System.monotonic_time(:millisecond) + window_ms
        {state, capped} = collect(state, deadline, max_events)
        {:ok, summarize(state, now(), pid, module, limit, capped)}

      nil ->
        {:error, "No process #{inspect(pid)} is running."}
    end
  end

  defp spec(:handle_call), do: @call_spec
  defp spec(_function), do: true

  defp now, do: System.monotonic_time(:nanosecond)

  defp collect(%{events: max_events} = state, _deadline, max_events), do: {state, true}

  defp collect(state, deadline, max_events) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      event when elem(event, 0) == :trace_ts ->
        collect(%{event(event, state) | events: state.events + 1}, deadline, max_events)
    after
      timeout -> {state, false}
    end
  end

  ## Events

  # A reply to a call the server made: since OTP 24 its tag is an alias, which
  # gen takes from the mailbox itself and never passes to handle_info.
  defp event({:trace_ts, _pid, :receive, {[:alias | ref], _reply}, _ts}, state)
       when is_reference(ref),
       do: state

  # A callback's own timeout, such as Process.sleep's.
  defp event({:trace_ts, _pid, :receive, :timeout, _ts}, %{current: {_, _}} = state), do: state

  defp event({:trace_ts, _pid, :receive, {:"$gen_call", {caller, tag}, _} = message, ts}, state),
    do: %{state | calls: Map.put(state.calls, tag, {ts, Trace.kind(message), caller})}

  defp event({:trace_ts, _pid, :receive, {:"$gen_cast", _} = message, ts}, state),
    do: %{state | casts: :queue.in({ts, Trace.kind(message), nil}, state.casts)}

  defp event({:trace_ts, _pid, :receive, {:system, _, _}, _ts}, state), do: state

  defp event({:trace_ts, _pid, :receive, message, ts}, state),
    do: %{state | infos: :queue.in({ts, "info " <> Trace.kind(message), nil}, state.infos)}

  defp event({:trace_ts, _pid, :call, {_, :handle_call, _}, {:tag, tag}, ts}, state),
    do: start(state, ts, :calls, tag)

  defp event({:trace_ts, _pid, :call, {_, :handle_cast, _}, ts}, state),
    do: start(state, ts, :casts, nil)

  defp event({:trace_ts, _pid, :call, {_, :handle_info, _}, ts}, state),
    do: start(state, ts, :infos, nil)

  defp event({:trace_ts, _pid, :call, {_, :handle_continue, _}, ts}, state),
    do: start(state, ts, :continue, nil)

  defp event({:trace_ts, _pid, :return_to, {:gen_server, _, _}, ts}, state), do: finish(state, ts)
  defp event(_event, state), do: state

  # A callback the server's own callback calls isn't a new message.
  defp start(%{current: {_, _}} = state, _ts, _from, _tag), do: state

  defp start(state, ts, :calls, tag) do
    case Map.pop(state.calls, tag) do
      {nil, _calls} -> unseen(state, ts)
      {message, calls} -> %{state | calls: calls, current: {ts, message}}
    end
  end

  defp start(state, ts, :continue, _tag), do: %{state | current: {ts, :continue}}
  defp start(%{backlog: backlog} = state, ts, _from, _tag) when backlog > 0, do: unseen(state, ts)

  defp start(state, ts, from, _tag) do
    case :queue.out(Map.fetch!(state, from)) do
      {{:value, message}, rest} ->
        state |> Map.put(from, rest) |> Map.put(:current, {ts, message})

      {:empty, _} ->
        unseen(state, ts)
    end
  end

  defp unseen(%{backlog: backlog} = state, ts) when backlog > 0,
    do: %{state | backlog: backlog - 1, current: {ts, :backlog}}

  defp unseen(state, ts), do: %{state | unmatched: state.unmatched + 1, current: {ts, :unmatched}}

  # A callback already running when the trace began.
  defp finish(%{current: nil} = state, ts),
    do: %{state | busy: state.busy + ts - state.started_at}

  defp finish(%{current: {started, message}} = state, ts) do
    state = %{state | current: nil, busy: state.busy + ts - started, handled: state.handled + 1}
    record(state, message, started, ts)
  end

  defp record(state, {arrived, kind, caller}, started, ended) do
    sample = {started - arrived, ended - started}
    state = %{state | samples: Map.update(state.samples, kind, [sample], &[sample | &1])}

    if caller,
      do: %{
        state
        | callers: Map.update(state.callers, caller, [ended - arrived], &[ended - arrived | &1])
      },
      else: state
  end

  defp record(state, _unpaired, _started, _ended), do: state

  ## Rows

  defp summarize(state, ended_at, pid, module, limit, capped) do
    busy = if state.current, do: state.busy + ended_at - elem(state.current, 0), else: state.busy
    span = max(ended_at - state.started_at, 1)

    {calls, messages} =
      state.samples
      |> Enum.map(&request_row/1)
      |> Enum.sort_by(& &1.total_us, :desc)
      |> Enum.split_with(&String.starts_with?(&1.request, "call "))

    callers =
      state.callers
      |> Enum.map(&caller_row/1)
      |> Enum.sort_by(& &1.blocked_total_us, :desc)

    summary = %{
      section: "summary",
      node: node(),
      process: inspect(pid),
      module: inspect(module),
      window_ms: div(span, 1_000_000),
      busy_percent: Float.round(busy * 100 / span, 1),
      handled: state.handled,
      queued_before: state.queued_before,
      unmatched: state.unmatched,
      message_queue_len: queue_length(pid)
    }

    sections = [
      Enum.map(calls, &Map.put(&1, :section, "calls")),
      Enum.map(messages, &Map.put(&1, :section, "messages")),
      callers |> Enum.take(limit) |> Enum.map(&caller_name/1)
    ]

    %{
      rows: [summary | Enum.flat_map(sections, &Enum.take(&1, limit))],
      total: 1 + length(calls) + length(messages) + length(callers),
      capped: capped,
      notes: if(summary.message_queue_len, do: [], else: ["The process exited during the trace."])
    }
  end

  defp request_row({kind, samples}) do
    waits = samples |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    handles = samples |> Enum.map(&elem(&1, 1)) |> Enum.sort()

    %{
      node: node(),
      request: kind,
      count: length(samples),
      wait_p50_us: percentile(waits, 50),
      wait_p95_us: percentile(waits, 95),
      wait_max_us: percentile(waits, 100),
      handle_p50_us: percentile(handles, 50),
      handle_p95_us: percentile(handles, 95),
      handle_max_us: percentile(handles, 100),
      total_us: div(Enum.sum(waits) + Enum.sum(handles), 1_000)
    }
  end

  defp caller_row({caller, blocked}) do
    %{
      section: "callers",
      node: node(),
      caller: caller,
      calls: length(blocked),
      blocked_total_us: div(Enum.sum(blocked), 1_000),
      blocked_max_us: div(Enum.max(blocked), 1_000)
    }
  end

  defp caller_name(%{caller: caller} = row) do
    name =
      with true <- node(caller) == node(),
           {:registered_name, name} when is_atom(name) <- Process.info(caller, :registered_name) do
        inspect(name)
      else
        _ -> nil
      end

    %{row | caller: inspect(caller)} |> Map.put(:name, name)
  end

  # Nearest rank, in microseconds.
  defp percentile(sorted, p) do
    index = max(ceil(length(sorted) * p / 100) - 1, 0)
    sorted |> Enum.at(index) |> div(1_000)
  end

  defp queue_length(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> nil
    end
  end
end
