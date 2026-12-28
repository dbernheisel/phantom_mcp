defmodule Phantom.Tools.Runtime.CallLatency do
  @moduledoc false

  # Times the messages one GenServer handles, in the trace session that
  # `Phantom.Tools.Runtime.Trace.run/4` opened. A message waits from the moment
  # it reaches the mailbox (its `receive` trace, stamped on arrival) until its
  # callback starts (`call` trace), and is handled until the callback returns
  # into gen_server (`return_to`). Callbacks are traced with `arity`, so their
  # arguments, the state among them, are never copied into a trace message;
  # their match specs pass on what pairs them with a message: handle_call's
  # reply tag, and the message handle_cast and handle_info got. The tracer cuts
  # each message to its kind and a hash, and pairs a callback only with an
  # arrival of the same message. Arrival order can't pair them: a callback
  # takes some messages itself (a Task's reply, an IO reply), and gen takes
  # system messages, so neither ever reaches a callback.
  #
  # Messages queued before the trace began have no arrival time: their
  # callbacks count as busy time only. A callback that matches no arrival
  # once those are used up counts as unmatched.
  #
  # A callback already running when the trace began sends no `return_to`: ERTS
  # sends one only for calls made while traced. It counts as busy until the
  # next callback gen_server starts, or until the process is seen back in
  # gen_server's loop, checked every 10 ms, or else to the window's end.

  alias Phantom.Tools.Runtime.Collect
  alias Phantom.Tools.Runtime.Trace

  @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2]
  @flags [:receive, :call, :return_to, :arity, :monotonic_timestamp]
  @poll_ms 10

  # Each passes on the function that called the callback, gen_server's own for
  # a new message, and what pairs it with that message. From is {pid, tag}:
  # only the tag leaves the trace.
  @call_spec [{[:_, {:_, :"$1"}, :_], [], [{:message, {{:tag, :"$1", {:caller}}}}]}]
  @message_spec [{[:"$1", :_], [], [{:message, {{:message, :"$1", {:caller}}}}]}]
  @continue_spec [{:_, [], [{:message, {{:continue, {:caller}}}}]}]

  defstruct [
    :pid,
    :started_at,
    :queued_before,
    :backlog,
    :current,
    arrived: %{},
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
        started_at = now()
        current = if in_callback?(pid), do: {started_at, :running}

        state = %__MODULE__{
          pid: pid,
          started_at: started_at,
          queued_before: queued,
          backlog: queued,
          current: current
        }

        :trace.process(session, pid, true, @flags)
        deadline = System.monotonic_time(:millisecond) + window_ms
        {state, capped} = collect(state, deadline, max_events)
        {:ok, summarize(state, now(), pid, module, limit, capped)}

      nil ->
        {:error, "No process #{inspect(pid)} is running."}
    end
  end

  defp spec(:handle_call), do: @call_spec
  defp spec(:handle_continue), do: @continue_spec
  defp spec(_function), do: @message_spec

  # Outside a callback, a GenServer is in gen_server's loop, or in sys's
  # handling a system message.
  defp in_callback?(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {module, _, _}} -> module not in [:gen_server, :sys, :erlang]
      nil -> false
    end
  end

  defp now, do: System.monotonic_time(:nanosecond)

  defp collect(%{events: max_events} = state, _deadline, max_events), do: {state, true}

  defp collect(state, deadline, max_events) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      event when elem(event, 0) == :trace_ts ->
        collect(%{event(event, state) | events: state.events + 1}, deadline, max_events)
    after
      wait(state, left) ->
        if left == 0, do: {state, false}, else: collect(poll(state), deadline, max_events)
    end
  end

  defp wait(%{current: {_, :running}}, left), do: min(left, @poll_ms)
  defp wait(_state, left), do: left

  defp poll(%{current: {_, :running}} = state) do
    if in_callback?(state.pid), do: state, else: finish(state, now())
  end

  defp poll(state), do: state

  ## Events

  # A reply to a call the server made: since OTP 24 its tag is an alias, which
  # gen takes from the mailbox itself and never passes to handle_info.
  defp event({:trace_ts, _pid, :receive, {[:alias | ref], _reply}, _ts}, state)
       when is_reference(ref),
       do: state

  # A callback's own timeout, such as Process.sleep's.
  defp event({:trace_ts, _pid, :receive, :timeout, _ts}, %{current: {_, _}} = state), do: state

  defp event({:trace_ts, _pid, :receive, {:"$gen_call", {caller, tag}, _} = message, ts}, state),
    do: arrive(state, {:call, tag}, {ts, Trace.kind(message), caller})

  defp event({:trace_ts, _pid, :receive, {:"$gen_cast", request} = message, ts}, state),
    do: arrive(state, {:cast, hash(request)}, {ts, Trace.kind(message), nil})

  defp event({:trace_ts, _pid, :receive, {:system, _, _}, _ts}, state), do: state

  defp event({:trace_ts, _pid, :receive, message, ts}, state),
    do: arrive(state, {:info, hash(message)}, {ts, "info " <> Trace.kind(message), nil})

  defp event({:trace_ts, _pid, :call, {_, :handle_call, _}, {:tag, tag, from}, ts}, state),
    do: start(state, ts, from, {:call, tag})

  defp event(
         {:trace_ts, _pid, :call, {_, :handle_cast, _}, {:message, request, from}, ts},
         state
       ),
       do: start(state, ts, from, {:cast, hash(request)})

  defp event(
         {:trace_ts, _pid, :call, {_, :handle_info, _}, {:message, message, from}, ts},
         state
       ),
       do: start(state, ts, from, {:info, hash(message)})

  defp event({:trace_ts, _pid, :call, {_, :handle_continue, _}, {:continue, from}, ts}, state),
    do: start(state, ts, from, :continue)

  defp event({:trace_ts, _pid, :return_to, {:gen_server, _, _}, ts}, state), do: finish(state, ts)
  defp event(_event, state), do: state

  # Copies of one message pair in the order they arrived.
  defp arrive(state, key, message) do
    queue = Map.get_lazy(state.arrived, key, &:queue.new/0)
    %{state | arrived: Map.put(state.arrived, key, :queue.in(message, queue))}
  end

  defp hash(message), do: :erlang.phash2(message, 4_294_967_296)

  # A callback the server's own callback calls isn't a new message.
  defp start(state, _ts, {module, _, _}, _key) when module != :gen_server, do: state

  # gen_server starts a callback only once the one before has returned, such
  # as one that was running when the trace began.
  defp start(%{current: {_, _}} = state, ts, from, key),
    do: state |> finish(ts) |> start(ts, from, key)

  defp start(state, ts, _from, :continue), do: %{state | current: {ts, :continue}}

  defp start(state, ts, _from, key) do
    with {:ok, queue} <- Map.fetch(state.arrived, key),
         {{:value, message}, rest} <- :queue.out(queue) do
      arrived =
        if :queue.is_empty(rest),
          do: Map.delete(state.arrived, key),
          else: Map.put(state.arrived, key, rest)

      %{state | arrived: arrived, current: {ts, message}}
    else
      _ -> unseen(state, ts)
    end
  end

  defp unseen(%{backlog: backlog} = state, ts) when backlog > 0,
    do: %{state | backlog: backlog - 1, current: {ts, :backlog}}

  defp unseen(state, ts), do: %{state | unmatched: state.unmatched + 1, current: {ts, :unmatched}}

  # No callback open: nothing to time.
  defp finish(%{current: nil} = state, _ts), do: state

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
      callers
    ]

    rows = sections |> share(limit - 1) |> Enum.map(&caller_name/1)

    %{
      rows: [summary | rows],
      total: 1 + length(calls) + length(messages) + length(callers),
      capped: capped,
      notes: notes(state, summary)
    }
  end

  defp notes(state, summary) do
    [
      summary.message_queue_len == nil && "The process exited during the trace.",
      match?({_, :running}, state.current) &&
        "A callback that began before the trace was still running when it ended.",
      state.queued_before > 0 &&
        "#{queued(state.queued_before)} already queued when the trace began. Their " <>
          "callbacks count as busy time only, but a copy of one that arrived again " <>
          "during the trace pairs with the later copy, so its wait reads short."
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp queued(1), do: "1 message was"
  defp queued(count), do: "#{count} messages were"

  # Splits the rows left after the summary between the sections, so a long one
  # can't crowd out the others: a section shorter than its share leaves the
  # rest to the longer ones.
  defp share(sections, budget) do
    {kept, _left} =
      sections
      |> Enum.with_index()
      |> Enum.sort_by(fn {rows, _index} -> length(rows) end)
      |> Enum.map_reduce({budget, length(sections)}, fn {rows, index}, {left, count} ->
        rows = Enum.take(rows, div(left, count))
        {{index, rows}, {left - length(rows), count - 1}}
      end)

    kept |> Enum.sort() |> Enum.flat_map(&elem(&1, 1))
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

    Map.merge(row, %{caller: inspect(caller), name: name, label: Collect.label_of(caller)})
  end

  defp caller_name(row), do: row

  @doc false
  # Nearest rank, in microseconds.
  def percentile(sorted, p) do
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
