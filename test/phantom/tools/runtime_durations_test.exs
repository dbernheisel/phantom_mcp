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

    def rescued(ms) do
      raises(ms)
    rescue
      _ -> sleeps(ms)
    end

    def raises(ms), do: {sleeps(ms), raise("boom")}

    def echo(term), do: {:echoed, term}
    def wait(pid), do: {send(pid, :waiting), receive(do: (:never -> :ok))}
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
  @timeout to_timeout(second: 10)

  # Runs `fun` while the durations of `Timed` are traced, and returns the rows
  # by function.
  defp durations(fun, args \\ %{}, opts \\ []) do
    trace = start_trace(args, opts)
    await_timing(Timed, :sleeps, 1)
    fun.()
    {:ok, result} = Task.await(trace, @timeout)
    {Map.new(result.rows, &{String.replace(&1.function, "#{inspect(Timed)}.", ""), &1}), result}
  end

  defp start_trace(args, opts \\ []) do
    args =
      Map.merge(%{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 500}, args)

    Task.async(fn -> Runtime.trace(args, opts) end)
  end

  # Until the calls are timed, after the check of their rate.
  defp await_timing(module, function, arity, tries \\ 500) do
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

  defp refute_session(tries \\ 100) do
    cond do
      not Keyword.has_key?(:trace.session_info(:all), @session_name) -> :ok
      tries == 0 -> flunk("a trace session was left behind")
      true -> Process.sleep(10) && refute_session(tries - 1)
    end
  end

  defp busy(count, start \\ fn -> :ok end) do
    pids =
      for _ <- 1..count do
        spawn(fn ->
          start.()
          spin()
        end)
      end

    on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)
    pids
  end

  defp spin do
    Busy.spin(1)
    spin()
  end

  defp queue_length(pid), do: pid |> Process.info(:message_queue_len) |> elem(1)

  describe "durations" do
    test "gives calls, p50, p95 and max near the known times" do
      {rows, result} =
        durations(fn ->
          for _ <- 1..18, do: Timed.sleeps(2)
          for _ <- 1..2, do: Timed.sleeps(40)
        end)

      assert %{calls: 20, unfinished: 0, p50_us: p50, p95_us: p95, max_us: max} =
               rows["sleeps/1"]

      assert p50 in 2_000..20_000
      assert p95 in 40_000..100_000
      assert max >= p95
      refute result.truncated
    end

    test "a caller's time has the time of what it calls, a tail call's too" do
      {rows, _result} =
        durations(fn ->
          Timed.outer(20)
          Timed.tail(20)
        end)

      assert %{calls: 1, max_us: outer} = rows["outer/1"]
      assert %{calls: 1, max_us: tail} = rows["tail/1"]
      assert outer >= 20_000 and tail >= 20_000
      assert %{calls: 2, max_us: sleeps} = rows["sleeps/1"]
      assert sleeps < 40_000
    end

    test "times calls that go through another module and back" do
      {rows, _result} = durations(fn -> Timed.each([10, 10]) end)

      assert %{calls: 1, unfinished: 0, max_us: each} = rows["each/1"]
      assert %{calls: 2, unfinished: 0, p50_us: inner} = rows["inner/1"]
      assert %{calls: 4, unfinished: 0, p50_us: sleeps} = rows["sleeps/1"]
      assert each >= 40_000
      assert inner in 20_000..39_000
      assert sleeps in 10_000..19_000
    end

    test "times a function that calls itself before it returns" do
      {rows, _result} = durations(fn -> Timed.walk([20, 20, 20]) end)

      # walk/1 for 3, 2, 1 and no times left.
      assert %{calls: 4, unfinished: 0, p50_us: p50, max_us: max} = rows["walk/1"]
      assert max >= 60_000
      assert p50 in 20_000..59_000
    end

    test "a call that raised ended where it was rescued" do
      {rows, _result} = durations(fn -> Timed.rescued(20) end)

      assert %{calls: 1, unfinished: 0, max_us: raises} = rows["raises/1"]
      assert %{calls: 1, unfinished: 0, max_us: rescued} = rows["rescued/1"]
      assert raises in 20_000..39_000
      assert rescued >= 40_000
    end

    test "counts a call that didn't return, without a time" do
      parent = self()

      {rows, _result} =
        durations(fn ->
          pid = spawn(fn -> Timed.wait(parent) end)
          on_exit(fn -> Process.exit(pid, :kill) end)
          assert_receive :waiting
        end)

      assert %{calls: 1, unfinished: 1, p50_us: nil, p95_us: nil, max_us: nil} = rows["wait/1"]
    end

    test "times one process alone when it's named" do
      parent = self()

      pid =
        spawn_link(fn ->
          receive do: (:go -> Timed.sleeps(1))
          send(parent, :done)
          receive do: (:never -> :ok)
        end)

      {rows, _result} =
        durations(
          fn ->
            Timed.sleeps(1)
            send(pid, :go)
            assert_receive :done
          end,
          %{"process" => inspect(pid)}
        )

      assert %{calls: 1} = rows["sleeps/1"]
    end

    test "never holds an argument or a result, in a trace message or in its answer" do
      trace = start_trace(%{})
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

      {:ok, result} = Task.await(trace, @timeout)
      assert Enum.any?(result.rows, &(&1.function =~ "echo/1"))
      refute JSON.encode!(result) =~ ~r/s3cr3t|echoed/
    end

    test "stops at its event cap and says so" do
      {rows, result} = durations(fn -> for _ <- 1..20, do: Timed.echo(1) end, %{}, max_events: 6)
      assert result.truncated
      assert "Stopped after 6 events." in result.notes
      assert %{calls: 3} = rows["echo/1"]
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

  describe "durations of a module that's too busy" do
    @args %{"mode" => "durations", "module" => inspect(Busy), "window_ms" => 2_000}

    test "doesn't start, and says what to pick instead" do
      busy(16)

      assert {:error, message} = Runtime.trace(@args)
      assert message =~ "more than 100,000 calls a second"
      assert message =~ "Pick one process"
      assert message =~ "another module"
      assert queue_length(self()) == 0
      refute_session()
    end

    test "one process of it that isn't busy can be timed" do
      busy(16)
      quiet = spawn_link(fn -> receive do: (:never -> :ok) end)

      assert {:ok, %{rows: []}} =
               Runtime.trace(%{@args | "window_ms" => 1} |> Map.put("process", inspect(quiet)))
    end

    test "stops when it gets busy after the check, with its mailbox empty" do
      busy(16, fn -> await_timing(Busy, :spin, 1) end)

      assert {:error, message} = Runtime.trace(@args)
      assert message =~ "got too busy while it was traced. Pick one process"
      assert queue_length(self()) == 0
      refute_session()
    end
  end

  test "leaves no message and no tracer behind" do
    trace = start_trace(%{"window_ms" => 100})
    await_timing(Timed, :sleeps, 1)
    monitor = trace.pid |> tracer() |> Process.monitor()
    assert {:ok, _result} = Task.await(trace, @timeout)
    assert_receive {:DOWN, ^monitor, :process, _tracer, _reason}

    assert {:ok, _result} =
             Runtime.trace(%{
               "mode" => "durations",
               "module" => inspect(Timed),
               "window_ms" => 1
             })

    assert Process.info(self(), [:messages, :monitors]) == [messages: [], monitors: []]
  end

  test "runs one at a time, and leaves no session behind" do
    first = start_trace(%{"window_ms" => 100})
    await_timing(Timed, :sleeps, 1)

    assert {:error, "A trace is already running on this node." <> _} =
             Runtime.trace(%{"mode" => "calls", "module" => inspect(Timed), "window_ms" => 1})

    assert {:ok, %{rows: []}} = Task.await(first, @timeout)
    refute_session()
  end

  test "a killed caller leaves no session behind" do
    args = %{"mode" => "durations", "module" => inspect(Timed), "window_ms" => 5_000}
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

  defp await_messages(pid, count, tries \\ 100) do
    {:messages, messages} = Process.info(pid, :messages)

    cond do
      length(messages) >= count -> messages
      tries == 0 -> flunk("expected #{count} trace messages, got: #{inspect(messages)}")
      true -> Process.sleep(10) && await_messages(pid, count, tries - 1)
    end
  end
end
