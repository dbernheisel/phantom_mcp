defmodule Phantom.Tools.RuntimeDurationsTest do
  # Not async: a node runs one trace at a time, and busy processes would slow
  # other tests down.
  use ExUnit.Case, async: false

  alias Phantom.Tools.Runtime

  defmodule Timed do
    def sleeps(ms), do: Process.sleep(ms)
    def outer(ms), do: {:ok, sleeps(ms)}
    def tail(ms), do: sleeps(ms)

    def each(times), do: Enum.map(times, fn ms -> inner([ms, ms]) end)
    def inner(times), do: times |> Enum.map(fn ms -> sleeps(ms) end) |> length()

    # On one line, so the calls to sleeps/1 and walk/1 return to the same place.
    def walk([]), do: []
    def walk([ms | rest]), do: [sleeps(ms) | walk(rest)]

    def above_tree(ms), do: {tree(3), sleeps(ms)}
    def tree(0), do: :leaf
    def tree(depth), do: Enum.map([1, 2], fn _ -> tree(depth - 1) end)

    def rescued(ms, call) do
      call.(ms)
    rescue
      _ -> sleeps(ms)
    end

    def raises(ms), do: {sleeps(ms), boom()}
    def boom, do: raise("boom")
    def maybe_raises(ms, raises?), do: {sleeps(ms), raises? && raise("boom")}
    def around(ms, wrap), do: {wrap.(fn -> {raises(ms), :never} end), sleeps(ms)}

    def echo(term), do: {:echoed, term}
    def fill, do: :ok
    def wait(pid), do: {send(pid, :waiting), receive(do: (:never -> :ok))}
  end

  # Not traced itself.
  defmodule Rescuer do
    def rescued(ms) do
      between(ms)
    rescue
      _ -> Process.sleep(ms)
    end

    def between(ms), do: {Timed.raises(ms), :never}

    def wrap(fun) do
      {call(fun), :ok}
    rescue
      _ -> :rescued
    end

    # Five callers up from what `fun` calls: one more than a return stack has.
    def far(fun) do
      {a(fun), :ok}
    rescue
      _ -> :rescued
    end

    def deep(ms), do: a(fn -> Timed.raises(ms) end)

    defp a(fun), do: {b(fun), :ok}
    defp b(fun), do: {c(fun), :ok}
    defp c(fun), do: {call(fun), :ok}
    defp call(fun), do: {fun.(), :ok}
  end

  defmodule Busy do
    def spin(n), do: n + 1
  end

  defmodule Router do
    use Phantom.Router, name: "RuntimeDurations", vsn: "1.0"

    mount_runtime_tools only: [:runtime_trace]
  end

  import Phantom.Test

  @session_name :phantom_runtime_trace
  @timeout to_timeout(second: 30)
  @max_events 200

  # No test here has a limit on how long something takes, since a busy machine
  # makes all of it slower. A time is at least what was slept, and at most what
  # the test measured around it, or what's left of its caller's time.

  # Runs `fun` while the durations of `Timed` are traced, and returns the rows
  # by function, and what `fun` did.
  defp durations(fun, args \\ %{}) do
    trace = start_trace(args)
    await_timing(Timed, :sleeps, 1)
    returned = fun.()
    end_trace()
    {:ok, result} = Task.await(trace, @timeout)
    {Map.new(result.rows, &{String.replace(&1.function, "#{inspect(Timed)}.", ""), &1}), returned}
  end

  # Its window is far longer than a test needs: `end_trace/0` ends it.
  defp start_trace(args \\ %{}, opts \\ []) do
    args =
      Map.merge(%{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 10_000}, args)

    opts = Keyword.merge([max_events: @max_events], opts)
    Task.async(fn -> Runtime.trace(args, opts) end)
  end

  # Fills the trace up to its event cap, from a process that it traces.
  defp end_trace, do: for(_ <- 1..@max_events, do: Timed.fill())

  # In microseconds, and never less than a trace of the same call says.
  defp measure(fun) do
    started_at = System.monotonic_time()
    fun.()

    ceil(
      (System.monotonic_time() - started_at) / System.convert_time_unit(1, :microsecond, :native)
    )
  end

  # Until the calls are timed, after the check of their rate.
  defp await_timing(module, function, arity, tries \\ 10_000) do
    cond do
      timing?({module, function, arity}) -> :ok
      tries == 0 -> flunk("the trace never began")
      true -> Process.sleep(1) && await_timing(module, function, arity, tries - 1)
    end
  end

  defp timing?(mfa) do
    case List.keyfind(:trace.session_info(:all), @session_name, 0) do
      nil -> false
      session -> :trace.info(session, mfa, :traced) == {:traced, :local}
    end
  rescue
    # The session ended meanwhile.
    ArgumentError -> false
  end

  defp refute_session(tries \\ 1_000) do
    cond do
      not Keyword.has_key?(:trace.session_info(:all), @session_name) -> :ok
      tries == 0 -> flunk("a trace session was left behind")
      true -> Process.sleep(10) && refute_session(tries - 1)
    end
  end

  defp busy(count) do
    pids = for _ <- 1..count, do: spawn(&spin/0)
    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)
  end

  defp spin do
    Busy.spin(1)
    spin()
  end

  describe "durations" do
    test "gives calls, p50, p95 and max near the known times" do
      slept = List.duplicate(2, 18) ++ [40, 40]

      {rows, measured} =
        durations(fn -> for ms <- slept, do: measure(fn -> Timed.sleeps(ms) end) end)

      # Of 20 in order, p50 is the 10th and p95 the 19th.
      assert [p50, p95, max] = for(at <- [9, 18, 19], do: Enum.at(Enum.sort(measured), at))
      assert %{calls: 20, unfinished: 0} = row = rows["sleeps/1"]
      assert row.p50_us in 2_000..p50
      assert row.p95_us in 40_000..p95
      assert row.max_us in 40_000..max
    end

    test "a caller's time has the time of what it calls, a tail call's too" do
      {rows, {outer, tail}} =
        durations(fn ->
          {measure(fn -> Timed.outer(20) end), measure(fn -> Timed.tail(20) end)}
        end)

      assert %{calls: 1, unfinished: 0} = rows["outer/1"]
      assert %{calls: 1, unfinished: 0} = rows["tail/1"]
      assert %{calls: 2, unfinished: 0} = rows["sleeps/1"]
      assert rows["outer/1"].max_us in 20_000..outer
      assert rows["tail/1"].max_us in 20_000..tail
      assert rows["sleeps/1"].p50_us in 20_000..min(outer, tail)
      assert rows["sleeps/1"].max_us in 20_000..max(outer, tail)
    end

    test "times calls that go through another module and back" do
      {rows, _returned} = durations(fn -> Timed.each([10, 10]) end)

      assert %{calls: 1, unfinished: 0, max_us: each} = rows["each/1"]
      assert %{calls: 2, unfinished: 0, p50_us: inner, max_us: longest_inner} = rows["inner/1"]
      assert %{calls: 4, unfinished: 0, p50_us: sleeps, max_us: longest} = rows["sleeps/1"]
      assert inner >= 20_000 and sleeps >= 10_000

      # Each has another call beside it in its caller's time.
      assert longest <= longest_inner - 10_000
      assert longest_inner <= each - 20_000
    end

    test "times a function that calls itself before it returns" do
      {rows, _returned} = durations(fn -> Timed.walk([20, 20, 20]) end)

      # walk/1 for 3, 2, 1 and no times left: p50 is the one with 1.
      assert %{calls: 4, unfinished: 0, p50_us: p50, max_us: max} = rows["walk/1"]
      assert p50 >= 20_000
      assert p50 <= max - 40_000
    end

    test "a call isn't over when one it made calls itself in a loop" do
      {rows, above} = durations(fn -> measure(fn -> Timed.above_tree(20) end) end)
      assert %{calls: 15, unfinished: 0} = rows["tree/1"]
      assert %{calls: 1, unfinished: 0, max_us: max} = rows["above_tree/1"]
      assert max in 20_000..above
    end

    test "a call that raised ended where it was rescued" do
      # Straight from it, and through another module, further than a return stack goes too.
      for call <- [&Timed.raises/1, &Rescuer.between/1, &Rescuer.deep/1] do
        {rows, _returned} = durations(fn -> Timed.rescued(20, call) end)

        assert %{calls: 1, unfinished: 0} = rows["boom/0"]
        assert %{calls: 1, unfinished: 0, max_us: raises} = rows["raises/1"]
        assert %{calls: 1, unfinished: 0, max_us: rescued} = rows["rescued/2"]
        assert raises >= 20_000
        assert raises <= rescued - 20_000
      end
    end

    test "a call that raised ended where another module rescued it, further up" do
      {rows, rescued} = durations(fn -> measure(fn -> Rescuer.rescued(20) end) end)

      assert %{calls: 1, unfinished: 0} = rows["boom/0"]
      assert %{calls: 1, unfinished: 0, max_us: raises} = rows["raises/1"]
      assert raises in 20_000..(rescued - 20_000)//1
    end

    test "a call isn't over when what rescued one it made is in use around it too" do
      {rows, measured} =
        durations(fn ->
          measure(fn -> Rescuer.wrap(fn -> {Timed.around(20, &Rescuer.wrap/1), :ok} end) end)
        end)

      assert %{calls: 1, unfinished: 0, max_us: raises} = rows["raises/1"]
      assert %{calls: 1, unfinished: 0, max_us: around} = rows["around/2"]
      assert around in 40_000..measured
      assert raises <= around - 20_000
    end

    test "has no time for a call that raised too far down, even when it's made again" do
      call = fn ms, raises? -> Rescuer.far(fn -> {Timed.maybe_raises(ms, raises?), :ok} end) end

      {rows, second} =
        durations(fn ->
          :rescued = call.(20, true)
          measure(fn -> call.(10, false) end)
        end)

      assert %{calls: 2, unfinished: 1, max_us: max} = rows["maybe_raises/2"]
      assert max in 10_000..second
    end

    test "counts a call that didn't return, without a time" do
      parent = self()

      {rows, _returned} =
        durations(fn ->
          pid = spawn(fn -> Timed.wait(parent) end)
          on_exit(fn -> Process.exit(pid, :kill) end)
          assert_receive :waiting, @timeout
        end)

      assert %{calls: 1, unfinished: 1, p50_us: nil, p95_us: nil, max_us: nil} = rows["wait/1"]
    end

    test "times one process alone when it's named" do
      parent = self()

      pid =
        spawn_link(fn ->
          receive do: (:go -> Timed.sleeps(1))
          end_trace()
          send(parent, :done)
          receive do: (:never -> :ok)
        end)

      {rows, _returned} =
        durations(
          fn ->
            Timed.sleeps(1)
            send(pid, :go)
            assert_receive :done, @timeout
          end,
          %{"process" => inspect(pid)}
        )

      assert %{calls: 1} = rows["sleeps/1"]
    end

    test "never holds an argument or a result, in a trace message or in its answer" do
      trace = start_trace()
      await_timing(Timed, :sleeps, 1)

      # Held back, so what the trace sends it can be read.
      tracer = tracer(trace.pid)
      :erlang.suspend_process(tracer)
      {:echoed, "s3cr3t"} = Timed.echo("s3cr3t")
      messages = await_messages(tracer, 2)
      :erlang.resume_process(tracer)

      assert Enum.any?(messages, &match?({:trace_ts, _, :call, {Timed, :echo, 1}, _, _}, &1))
      assert Enum.any?(messages, &match?({:trace_ts, _, :return_to, _, _}, &1))
      refute inspect(messages, limit: :infinity, printable_limit: :infinity) =~ ~r/s3cr3t|echoed/

      end_trace()
      {:ok, result} = Task.await(trace, @timeout)
      assert Enum.any?(result.rows, &(&1.function =~ "echo/1"))
      refute JSON.encode!(result) =~ ~r/s3cr3t|echoed/
    end

    test "stops at its event cap and says so" do
      trace = start_trace(%{}, max_events: 6)
      await_timing(Timed, :sleeps, 1)
      for _ <- 1..20, do: Timed.echo(1)

      assert {:ok, %{rows: [%{calls: 3}], truncated: true, notes: notes}} =
               Task.await(trace, @timeout)

      assert "Stopped after 6 events." in notes
    end

    test "needs a module, and a process that runs" do
      assert {:error, "Mode durations needs a module."} =
               Runtime.trace(%{"mode" => "durations"})

      assert {:error, "No module MyApp.NoSuchModule is loaded."} =
               Runtime.trace(%{"mode" => "durations", "module" => "MyApp.NoSuchModule"})

      assert {:error, "No process " <> _} =
               Runtime.trace(%{
                 "mode" => "durations",
                 "module" => inspect(Timed),
                 "process" => "MyApp.NoSuchProcess"
               })
    end

    test "is a mode of runtime_trace" do
      Phantom.Test.start(router: Router)

      assert %{structuredContent: %{rows: []}} =
               Router
               |> build_session()
               |> call_tool(:runtime_trace, %{
                 mode: "durations",
                 module: inspect(Timed),
                 window_ms: 1
               })
    end
  end

  # With the option `calls: true`, which the dashboard's Trace page has.
  describe "each call of durations" do
    test "names its caller and its time, in call order" do
      {calls, measured} = calls(fn -> measure(fn -> Timed.each([10, 30]) end) end)

      assert [
               {"each/1", nil},
               {"anonymous fn/1 in each/1", "each/1"},
               {"inner/1", "anonymous fn/1 in each/1"},
               {"anonymous fn/1 in inner/1", "inner/1"},
               {"sleeps/1", "anonymous fn/1 in inner/1"},
               {"anonymous fn/1 in inner/1", "inner/1"},
               {"sleeps/1", "anonymous fn/1 in inner/1"},
               {"anonymous fn/1 in each/1", "each/1"},
               {"inner/1", "anonymous fn/1 in each/1"} | _
             ] = callers(calls)

      assert [each | _] = calls
      assert [short, short_too, long, long_too] = for(%{function: "sleeps/1"} = c <- calls, do: c)
      for call <- [short, short_too], do: assert(call.time_ns >= 10_000_000)
      for call <- [long, long_too], do: assert(call.time_ns >= 30_000_000)
      assert div(each.time_ns, 1_000) in 80_000..measured
      assert long.started_ns >= short_too.started_ns + short_too.time_ns
      assert Enum.uniq(for call <- calls, do: call.process) == [inspect(self())]
    end

    test "has the function that ended in a call to another as that one's caller" do
      {calls, _returned} = calls(fn -> Timed.tail(1) end)
      assert callers(calls) == [{"tail/1", nil}, {"sleeps/1", "tail/1"}]
    end

    test "is made by no call of another process, or one that's over" do
      {calls, _returned} =
        calls(fn ->
          Timed.sleeps(1)
          Task.await(Task.async(fn -> Timed.outer(1) end))
          Timed.sleeps(1)
        end)

      assert callers(calls) == [
               {"sleeps/1", nil},
               {"outer/1", nil},
               {"sleeps/1", "outer/1"},
               {"sleeps/1", nil}
             ]
    end

    test "is made by no call that waits for it in another process" do
      in_a_task = fn ms -> Task.await(Task.async(fn -> Timed.sleeps(ms) end)) end
      {calls, _returned} = calls(fn -> Timed.rescued(1, in_a_task) end)
      assert callers(calls) == [{"rescued/2", nil}, {"sleeps/1", nil}]
      assert [%{process: waits}, %{process: sleeps}] = calls
      assert waits != sleeps
    end

    test "is made by a function that rescued, and not by the one that raised" do
      {calls, _returned} = calls(fn -> Timed.rescued(1, &Timed.raises/1) end)

      assert callers(calls) == [
               {"rescued/2", nil},
               {"raises/1", "rescued/2"},
               {"sleeps/1", "raises/1"},
               {"boom/0", "raises/1"},
               {"sleeps/1", "rescued/2"}
             ]
    end

    test "has no time, and no calls after, when the trace can't tell its end" do
      {calls, _returned} =
        calls(fn ->
          Rescuer.far(fn -> {Timed.maybe_raises(1, true), :ok} end)
          Timed.sleeps(1)
        end)

      assert callers(calls) ==
               [{"maybe_raises/2", nil}, {"sleeps/1", "maybe_raises/2"}, {"sleeps/1", nil}]

      assert [%{time_ns: nil}, %{time_ns: _}, %{time_ns: _}] = calls
    end

    test "has a time only when the function's row has it too" do
      parent = self()

      {result, _returned} =
        trace_calls(fn ->
          pid = spawn(fn -> Timed.wait(parent) end)
          on_exit(fn -> Process.exit(pid, :kill) end)
          assert_receive :waiting, @timeout
          Timed.walk([1, 1])
          Rescuer.far(fn -> {Timed.maybe_raises(1, true), :ok} end)
          Timed.outer(1)
        end)

      by_function = Enum.group_by(result.calls, & &1.function, & &1.time_ns)

      for row <- result.rows do
        times = by_function[row.function]
        assert length(times) == row.calls
        assert Enum.count(times, &is_nil/1) == row.unfinished
        longest = times |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)
        assert (longest && div(longest, 1_000)) == row.max_us
      end
    end

    test "has a time that isn't rounded, so that many short ones add up" do
      {calls, _returned} = calls(fn -> for _ <- 1..50, do: Timed.echo(:ok) end)
      assert length(calls) == 50
      assert Enum.any?(calls, &(rem(&1.time_ns, 1_000) != 0))
    end

    test "holds no argument and no result" do
      {result, _returned} = trace_calls(fn -> Timed.echo("s3cr3t") end)
      assert Enum.any?(result.calls, &(&1.function =~ "echo/1"))
      refute inspect(result, limit: :infinity, printable_limit: :infinity) =~ ~r/s3cr3t|echoed/
    end

    test "is left out without the option, and never reaches an agent" do
      args = %{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 1}
      assert {:ok, result} = Runtime.trace(args)
      refute is_map_key(result, :calls)
      assert {:ok, %{calls: []}} = Runtime.trace(args, calls: true)

      assert {:reply, reply, _session} =
               Runtime.runtime_trace(args, %Phantom.Session{id: "s"}, calls: true)

      refute is_map_key(reply.structuredContent, :calls)
    end
  end

  defp trace_calls(fun) do
    trace = start_trace(%{}, calls: true)
    await_timing(Timed, :sleeps, 1)
    returned = fun.()
    end_trace()
    {:ok, result} = Task.await(trace, @timeout)
    {result, returned}
  end

  # Without those that `end_trace/0` made, and the module's name.
  defp calls(fun) do
    {result, returned} = trace_calls(fun)

    calls =
      for call <- result.calls,
          function = String.replace(call.function, "#{inspect(Timed)}.", ""),
          function != "fill/0",
          do: %{call | function: function}

    {calls, returned}
  end

  defp callers(calls) do
    functions = Map.new(calls, &{&1.id, &1.function})
    for call <- calls, do: {call.function, functions[call.caller]}
  end

  describe "durations of a module that's too busy" do
    @args %{"mode" => "durations", "module" => inspect(Busy), "window_ms" => 10_000}

    test "doesn't start, and says what to pick instead" do
      busy(16)

      assert {:error, message} = Runtime.trace(@args)
      assert message =~ "more than 100,000 calls a second"
      assert message =~ "Pick one process"
      assert message =~ "another module"
      refute_session()
    end

    test "one process of it that isn't busy can be timed" do
      busy(16)
      quiet = spawn_link(fn -> receive do: (:never -> :ok) end)

      assert {:ok, %{rows: []}} =
               Runtime.trace(%{@args | "window_ms" => 1} |> Map.put("process", inspect(quiet)))
    end

    test "ends its tracer, and the messages that wait, when it gets busy after the check" do
      trace = Task.async(fn -> Runtime.trace(@args) end)
      await_timing(Busy, :spin, 1)
      tracer = tracer(trace.pid)
      monitor = Process.monitor(tracer)

      # Held back while 16 processes make more calls than may wait.
      :erlang.suspend_process(tracer)
      for _ <- 1..16, do: spawn_link(fn -> for _ <- 1..400, do: Busy.spin(1) end)
      await_waiting(tracer, 6_400)
      :erlang.resume_process(tracer)

      assert_receive {:DOWN, ^monitor, :process, _tracer, :too_busy}, @timeout
      assert {:error, message} = Task.await(trace, @timeout)
      assert message =~ "got too busy while it was traced. Pick one process"
      refute_session()
    end
  end

  test "leaves no message and no tracer behind" do
    trace = start_trace()
    await_timing(Timed, :sleeps, 1)
    monitor = trace.pid |> tracer() |> Process.monitor()
    end_trace()
    assert {:ok, _result} = Task.await(trace, @timeout)
    assert_receive {:DOWN, ^monitor, :process, _tracer, _reason}, @timeout

    # In this process, up to the end of its window.
    args = %{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 1}
    assert {:ok, %{rows: [], truncated: false}} = Runtime.trace(args)
    assert Process.info(self(), [:messages, :monitors]) == [messages: [], monitors: []]
  end

  test "runs one at a time, and leaves no session behind" do
    first = start_trace()
    await_timing(Timed, :sleeps, 1)

    assert {:error, "A trace is already running on this node." <> _} =
             Runtime.trace(%{"mode" => "calls", "module" => inspect(Timed), "window_ms" => 1})

    end_trace()
    assert {:ok, %{rows: [%{function: _fill}]}} = Task.await(first, @timeout)
    refute_session()
  end

  test "a killed caller leaves no session behind" do
    args = %{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 10_000}
    caller = spawn(fn -> Runtime.trace(args) end)
    await_timing(Timed, :sleeps, 1)
    monitor = caller |> tracer() |> Process.monitor()
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, _tracer, _reason}, @timeout
    refute_session()
  end

  # The process that a trace's messages go to.
  defp tracer(caller) do
    {:monitors, [process: tracer]} = Process.info(caller, :monitors)
    tracer
  end

  defp await_waiting(pid, count, tries \\ 1_000) do
    {:message_queue_len, waiting} = Process.info(pid, :message_queue_len)

    cond do
      waiting >= count -> :ok
      tries == 0 -> flunk("expected #{count} trace messages, got #{waiting}")
      true -> Process.sleep(10) && await_waiting(pid, count, tries - 1)
    end
  end

  defp await_messages(pid, count, tries \\ 1_000) do
    {:messages, messages} = Process.info(pid, :messages)

    cond do
      length(messages) >= count -> messages
      tries == 0 -> flunk("expected #{count} trace messages, got: #{inspect(messages)}")
      true -> Process.sleep(10) && await_messages(pid, count, tries - 1)
    end
  end
end
