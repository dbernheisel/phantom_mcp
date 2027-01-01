defmodule Phantom.Tools.Runtime.Trace do
  @moduledoc false

  # One bounded trace on this node, called for by the calling process, on an OTP
  # trace session of its own. The session is destroyed when the trace ends; if the
  # caller is killed first, its session handle is garbage collected, which
  # destroys the session too. Only metadata leaves the trace: senders,
  # message kinds, function names, exit reason classes. Never message contents.

  alias Phantom.Tools.Runtime.CallLatency
  alias Phantom.Tools.Runtime.Durations

  @session_name :phantom_runtime_trace

  @type result :: %{rows: [map()], capped: boolean()}

  @spec run(String.t(), term(), non_neg_integer(), pos_integer()) ::
          {:ok, result()} | {:error, String.t()}
  def run(mode, target, window_ms, max_events) do
    if lock() do
      {tracer, target} = tracer(mode, target, max_events)
      session = :trace.session_create(@session_name, tracer, [])

      try do
        trace(mode, session, target, window_ms, max_events)
      after
        stop(tracer)
        :trace.session_destroy(session)
        flush()
        Process.unregister(__MODULE__)
      end
    else
      {:error, "A trace is already running on this node. Try again when it ends."}
    end
  end

  defp lock do
    Process.register(self(), __MODULE__)
  rescue
    ArgumentError -> false
  end

  # The caller, but for durations, whose messages could be too many for it.
  defp tracer("durations", target, max_events) do
    tracer = Durations.start_tracer(max_events)
    {tracer, Map.put(target, :tracer, tracer)}
  end

  defp tracer(_mode, target, _max_events), do: {self(), target}

  defp stop(tracer) when tracer == self(), do: :ok
  defp stop(tracer), do: Process.exit(tracer, :kill)

  defp trace("messages_to", session, target, window_ms, max_events) do
    # The pattern first: until it's set, every send is traced.
    :trace.send(session, [{[target, :_], [], []}], [])
    :trace.process(session, :all, true, [:send])

    {events, capped} = collect(deadline(window_ms), max_events, &sender_and_kind/1)

    rows =
      events
      |> Enum.frequencies()
      |> Enum.map(fn {{sender, kind}, count} ->
        %{node: node(), sender: inspect(sender), kind: kind, count: count}
      end)
      |> Enum.sort_by(& &1.count, :desc)

    {:ok, %{rows: rows, capped: capped}}
  end

  defp trace("calls", session, module, window_ms, _max_events) do
    :trace.process(session, :all, true, [:call])
    :trace.function(session, {module, :_, :_}, true, [:call_time])
    Process.sleep(window_ms)

    rows =
      for {function, calls, time_us} <- call_times(session, module),
          do: %{node: node(), function: function, calls: calls, time_us: time_us}

    {:ok, %{rows: Enum.sort_by(rows, & &1.time_us, :desc), capped: false}}
  end

  defp trace("call_latency", session, target, window_ms, max_events),
    do: CallLatency.trace(session, target, window_ms, max_events)

  defp trace("durations", session, target, window_ms, _max_events),
    do: Durations.trace(session, target, window_ms)

  defp trace("exits", session, target, window_ms, max_events) do
    :trace.process(session, target, true, [:procs])
    {events, capped} = collect(deadline(window_ms), max_events, & &1, &exit_of?(&1, target))
    {:ok, %{rows: Enum.map(events, &event_row/1), capped: capped}}
  end

  @doc false
  # The calls and time of each function called since its `call_time` trace began.
  def call_times(session, module) do
    for {function, arity} <- module.module_info(:functions),
        {:call_time, [_ | _] = per_process} <-
          [:trace.info(session, {module, function, arity}, :call_time)] do
      {calls, time_us} =
        Enum.reduce(per_process, {0, 0}, fn {_pid, count, s, us}, {calls, time} ->
          {calls + count, time + s * 1_000_000 + us}
        end)

      {Exception.format_mfa(module, function, arity), calls, time_us}
    end
  end

  defp deadline(window_ms), do: System.monotonic_time(:millisecond) + window_ms

  # What `keep` takes from each trace message, until the deadline, `max_events`,
  # or `stop?` says so.
  defp collect(deadline, max_events, keep, stop? \\ fn _ -> false end),
    do: collect(deadline, max_events, keep, stop?, [], 0)

  defp collect(_deadline, max_events, _keep, _stop?, events, max_events),
    do: {Enum.reverse(events), true}

  defp collect(deadline, max_events, keep, stop?, events, count) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      event when elem(event, 0) == :trace ->
        events = [keep.(event) | events]

        if stop?.(event),
          do: {Enum.reverse(events), false},
          else: collect(deadline, max_events, keep, stop?, events, count + 1)
    after
      timeout -> {Enum.reverse(events), false}
    end
  end

  # A trace message has a copy of the whole message sent, which can be large.
  defp sender_and_kind({:trace, sender, :send, message, _to}), do: {sender, kind(message)}

  defp exit_of?({:trace, pid, :exit, _reason}, pid), do: true
  defp exit_of?(_event, _target), do: false

  defp event_row({:trace, pid, :spawn, child, mfa}),
    do: row(pid, "spawn", child, Phantom.Tools.Runtime.Collect.format_mfa(mfa))

  defp event_row({:trace, pid, :exit, reason}), do: row(pid, "exit", nil, reason_class(reason))

  defp event_row({:trace, pid, event, other}) when is_pid(other) or is_port(other),
    do: row(pid, to_string(event), other, nil)

  defp event_row({:trace, pid, event, _info}), do: row(pid, to_string(event), nil, nil)

  defp event_row({:trace, pid, event, _a, _b}), do: row(pid, to_string(event), nil, nil)

  defp row(pid, event, other, detail),
    do: %{
      node: node(),
      process: inspect(pid),
      event: event,
      other: other && inspect(other),
      detail: detail
    }

  defp reason_class(reason) when is_atom(reason), do: to_string(reason)
  defp reason_class({:shutdown, _}), do: "shutdown"
  defp reason_class({%{__exception__: true} = exception, _}), do: inspect(exception.__struct__)
  defp reason_class({reason, _}) when is_atom(reason), do: to_string(reason)
  defp reason_class(_reason), do: "other"

  @doc false
  # What kind of message it is, without what's in it.
  def kind({:"$gen_call", _from, request}), do: "call " <> kind(request)
  def kind({:"$gen_cast", request}), do: "cast " <> kind(request)
  def kind(message) when is_atom(message), do: inspect(message)

  def kind(message) when is_tuple(message) and is_atom(elem(message, 0)),
    do: inspect(elem(message, 0))

  def kind(message) when is_tuple(message), do: "tuple"
  def kind(message) when is_binary(message), do: "binary"
  def kind(message) when is_list(message), do: "list"
  def kind(message) when is_map(message), do: "map"
  def kind(message) when is_number(message), do: "number"
  def kind(_message), do: "other"

  defp flush do
    receive do
      event when elem(event, 0) in [:trace, :trace_ts] -> flush()
    after
      0 -> :ok
    end
  end
end
