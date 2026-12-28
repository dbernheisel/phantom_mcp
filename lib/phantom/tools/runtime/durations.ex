defmodule Phantom.Tools.Runtime.Durations do
  @moduledoc false

  # Times each call to one module's functions, in the trace session that
  # `Phantom.Tools.Runtime.Trace.run/4` opened. A call's message has its
  # function, arity and return stack, which is functions, arities and lines. A
  # `return_to` message names only the function that runs next. So no message
  # holds an argument or a result.
  #
  # `return_to` comes once for a chain of tail calls, and names no call that
  # ended. Calls with the same return stack are one chain and end together. An
  # exception ends every call above the one that rescues it.
  #
  # ERTS leaves repeats out of a stack, so a function that calls itself before
  # it returns has the stack of a tail call. `ended_at` marks such a call: it
  # stands unless another `return_to` shows that the call was still open.
  #
  # When the trace can't know whether a call ended, the call is `doubtful`. It
  # has a time only if its own `return_to` comes after all.
  #
  # A trace has no back-pressure: busy processes fill the mailbox faster than
  # any reader empties it. So calls are first counted, without messages, and the
  # trace doesn't start when there are too many. In case they come later, the
  # tracer is a process of its own that looks at its mailbox before each message
  # and exits when it's too long, as redbug's does. A process that exited gets no
  # more messages, while ending the session takes long enough on a busy node for
  # millions more to arrive.

  alias Phantom.Tools.Runtime.CallLatency
  alias Phantom.Tools.Runtime.Trace

  @flags [:call, :return_to, :arity, :monotonic_timestamp]
  # Four frames told chains apart as well as eight did, for half the memory.
  @return_stack [{:_, [], [{:message, {:current_stacktrace, 4}}]}]
  @count_ms 100
  @max_calls_per_second 100_000
  # As redbug's `max_queue`.
  @max_waiting 5_000

  defstruct open: %{}, calls: %{}, times: %{}, events: 0

  @doc false
  # The session's tracer. It waits for `trace/3` to say how long to run.
  def start_tracer(max_events) do
    caller = self()
    Process.spawn(fn -> await_start(caller, max_events) end, priority: :high)
  end

  def trace(session, %{module: module, process: process, tracer: tracer}, window_ms) do
    :trace.process(session, process, true, @flags)

    with :ok <- check_rate(session, module) do
      monitor = Process.monitor(tracer)
      send(tracer, {:start, System.monotonic_time(:millisecond) + window_ms})
      :trace.function(session, {module, :_, :_}, @return_stack, [:local])

      receive do
        {^tracer, state, capped} ->
          Process.demonitor(monitor, [:flush])
          {:ok, %{rows: rows(state), capped: capped}}

        {:DOWN, ^monitor, :process, _tracer, :too_busy} ->
          too_busy("#{inspect(module)} got too busy while it was traced")

        {:DOWN, ^monitor, :process, _tracer, reason} ->
          exit(reason)
      end
    end
  end

  defp check_rate(session, module) do
    if calls_per_second(session, module) > @max_calls_per_second,
      do: too_busy("#{inspect(module)} gets more than 100,000 calls a second"),
      else: :ok
  end

  defp calls_per_second(session, module) do
    started_at = System.monotonic_time(:microsecond)
    :trace.function(session, {module, :_, :_}, true, [:call_time])
    Process.sleep(@count_ms)
    counts = Trace.call_times(session, module)
    elapsed = System.monotonic_time(:microsecond) - started_at
    :trace.function(session, {module, :_, :_}, false, [:call_time])

    calls = counts |> Enum.map(fn {_function, calls, _time_us} -> calls end) |> Enum.sum()
    div(calls * 1_000_000, elapsed)
  end

  defp too_busy(why),
    do: {:error, "#{why}. Pick one process with fewer calls, or another module."}

  ## The tracer

  defp await_start(caller, max_events) do
    # The caller's session ends with it, and so does the tracer.
    monitor = Process.monitor(caller)

    receive do
      {:start, deadline} ->
        {state, capped} = collect(%__MODULE__{}, deadline, max_events, monitor)
        send(caller, {self(), state, capped})

      {:DOWN, ^monitor, :process, _caller, _reason} ->
        :ok
    end
  end

  defp collect(%{events: max_events} = state, _deadline, max_events, _monitor), do: {state, true}

  defp collect(state, deadline, max_events, monitor) do
    {:message_queue_len, waiting} = Process.info(self(), :message_queue_len)
    if waiting > @max_waiting, do: exit(:too_busy)

    receive do
      {:DOWN, ^monitor, :process, _caller, _reason} ->
        exit(:normal)

      event when elem(event, 0) == :trace_ts ->
        collect(%{event(event, state) | events: state.events + 1}, deadline, max_events, monitor)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {state, false}
    end
  end

  ## Events

  defp event({:trace_ts, pid, :call, function, return_stack, ts}, state) do
    call = %{
      function: function,
      returns_to: returns_to(return_stack),
      return_stack: return_stack,
      started_at: ts,
      ended_at: nil,
      doubtful: false
    }

    %{
      state
      | open: Map.update(state.open, pid, [call], &[call | &1]),
        calls: Map.update(state.calls, function, 1, &(&1 + 1))
    }
  end

  defp event({:trace_ts, pid, :return_to, function, ts}, state) do
    {ended, open} = state.open |> Map.get(pid, []) |> return(function, ts)
    %{state | open: Map.put(state.open, pid, open), times: times(ended, state.times)}
  end

  defp returns_to([{module, function, arity, _location} | _]), do: {module, function, arity}
  defp returns_to([]), do: :undefined

  # The calls that ended, and those still open, the latest first.
  defp return(open, function, ts) do
    case Enum.split_while(open, &(&1.function != function and not could_return_to?(&1, function))) do
      # A caller too far up for any return stack rescued an exception, and the
      # calls it made ended, or a call that counts as ended returned.
      {_open, []} ->
        {[], Enum.map(open, &%{&1 | doubtful: true})}

      {above, [%{returns_to: ^function} = call | below]} ->
        {chained, below} = chain(below, call.return_stack, ts)
        {end_at([%{call | ended_at: nil, doubtful: false} | above] ++ chained, ts), below}

      {above, [%{function: ^function} | _] = open} ->
        {end_at(above, ts), open}

      # A caller further up rescued an exception, which ended every call it made.
      {above, [call | _] = open} ->
        rescuer = Enum.drop_while(call.return_stack, &(not frame_of?(&1, function)))
        {ended, open} = made_by(rescuer, open)
        {end_at(above ++ ended, ts), open}
    end
  end

  defp could_return_to?(%{ended_at: nil} = call, function),
    do: Enum.any?(call.return_stack, &frame_of?(&1, function))

  defp could_return_to?(call, function), do: call.returns_to == function

  defp frame_of?({module, function, arity, _location}, mfa), do: {module, function, arity} == mfa

  # The latest open calls that the rescuer made. The frames after its own tell it
  # from another use of the same function, and each older call sees more of them.
  defp made_by(_rescuer, []), do: {[], []}

  defp made_by(rescuer, [call | below] = open) do
    case from_frame(call.return_stack, rescuer) do
      [] ->
        {[], open}

      rescuer ->
        {ended, open} = made_by(rescuer, below)
        {[call | ended], open}
    end
  end

  defp from_frame([], _rescuer), do: []

  defp from_frame([_ | callers] = stack, rescuer),
    do: if(List.starts_with?(stack, rescuer), do: stack, else: from_frame(callers, rescuer))

  # The calls below that ended in one chain of tail calls with the one that
  # returned. One that calls itself is only marked.
  defp chain(open, return_stack, ts) do
    case Enum.split_while(open, & &1.ended_at) do
      {_marked, [%{return_stack: ^return_stack, function: same, returns_to: same} | _]} ->
        {maybe_ended, open} =
          Enum.split_while(open, &(&1.ended_at || &1.return_stack == return_stack))

        {[], end_at(maybe_ended, ts) ++ open}

      {marked, [%{return_stack: ^return_stack} = call | below]} ->
        {chained, below} = chain(below, return_stack, ts)
        {[call | marked] ++ chained, below}

      _not_in_the_chain ->
        {[], open}
    end
  end

  defp end_at(calls, ts), do: Enum.map(calls, &%{&1 | ended_at: &1.ended_at || ts})

  defp times(ended, times) do
    ended
    |> Enum.reject(& &1.doubtful)
    |> Enum.reduce(times, fn call, times ->
      time = call.ended_at - call.started_at
      Map.update(times, call.function, [time], &[time | &1])
    end)
  end

  ## Rows

  defp rows(state) do
    marked = state.open |> Map.values() |> List.flatten() |> Enum.filter(& &1.ended_at)
    times = times(marked, state.times)

    state.calls
    |> Enum.map(fn {function, calls} -> row(function, calls, Map.get(times, function, [])) end)
    |> Enum.sort_by(&(&1.p95_us || -1), :desc)
  end

  defp row({module, function, arity}, calls, times) do
    sorted = Enum.sort(times)

    %{
      node: node(),
      function: Exception.format_mfa(module, function, arity),
      calls: calls,
      p50_us: percentile(sorted, 50),
      p95_us: percentile(sorted, 95),
      max_us: percentile(sorted, 100),
      unfinished: calls - length(times)
    }
  end

  defp percentile([], _p), do: nil
  defp percentile(sorted, p), do: CallLatency.percentile(sorted, p)
end
