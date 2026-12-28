defmodule Phantom.Tools.RuntimeBroadwayBufferTest do
  # Each test has a buffer of its own, which hears every pipeline on the node.
  use ExUnit.Case, async: true, group: :broadway

  import ExUnit.CaptureLog

  alias Phantom.Tools.Runtime.BroadwayBuffer

  @minute to_timeout(minute: 1)

  setup %{test: test} do
    now = :atomics.new(1, [])
    name = Module.concat(__MODULE__, "Buffer#{:erlang.phash2(test)}")
    {:ok, name: name, now: now, clock: fn -> :atomics.get(now, 1) end}
  end

  defp start(context, opts \\ []),
    do:
      start_supervised!(
        {BroadwayBuffer, Keyword.merge([name: context.name, clock: context.clock], opts)}
      )

  defp pass(context, minutes), do: :atomics.add(context.now, 1, round(minutes * @minute))

  defp prune(pid) do
    send(pid, :prune)
    :sys.get_state(pid)
  end

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp processed(pipeline, ok, failed, ms) do
    :telemetry.execute([:broadway, :processor, :stop], %{duration: native(ms)}, %{
      topology_name: pipeline,
      processor_key: :default,
      successful_messages_to_ack: [],
      successful_messages_to_forward: List.duplicate(:message, ok),
      failed_messages: List.duplicate(:message, failed)
    })
  end

  defp handled(pipeline, ms, outcome \\ :stop) do
    :telemetry.execute([:broadway, :processor, :message, outcome], %{duration: native(ms)}, %{
      topology_name: pipeline,
      processor_key: :default,
      message: :message
    })
  end

  defp batched(pipeline, count, ms) do
    metadata = %{topology_name: pipeline, batcher_key: :s3}
    started = Map.put(metadata, :messages, List.duplicate(:message, count))
    :telemetry.execute([:broadway, :batcher, :start], %{system_time: 0}, started)
    :telemetry.execute([:broadway, :batcher, :stop], %{duration: native(ms)}, metadata)
  end

  defp batch_processed(pipeline, ok, failed, ms) do
    :telemetry.execute([:broadway, :batch_processor, :stop], %{duration: native(ms)}, %{
      topology_name: pipeline,
      batch_info: %{batcher: :s3},
      successful_messages: List.duplicate(:message, ok),
      failed_messages: List.duplicate(:message, failed)
    })
  end

  defp read(context) do
    {:ok, read} = BroadwayBuffer.read(context.name)
    read
  end

  defp stage(context, kind, key), do: read(context).stages[{context.test, kind, key}]

  defp handlers(name) do
    [:broadway]
    |> :telemetry.list_handlers()
    |> Enum.filter(&match?({BroadwayBuffer, ^name, _}, &1.id))
  end

  describe "the figures" do
    test "of processors count messages and failures, and time each message", context do
      start(context)

      processed(context.test, 3, 1, 40)
      processed(context.test, 2, 0, 20)
      for ms <- [5, 10, 15], do: handled(context.test, ms)
      handled(context.test, 30, :exception)

      assert %{messages: 6, failed: 1, worked_us: 60_000, p50_us: 10_000, p95_us: 30_000} =
               stage(context, :processors, :default)
    end

    test "of a batcher count the messages it got, and have no failures or times", context do
      start(context)
      batched(context.test, 7, 2)

      assert %{messages: 7, failed: 0, worked_us: 2_000, p50_us: nil, p95_us: nil} =
               stage(context, :batcher, :s3)
    end

    test "of batch processors count messages and time each batch", context do
      start(context)
      batch_processed(context.test, 4, 0, 10)
      batch_processed(context.test, 0, 2, 90)

      assert %{messages: 6, failed: 2, worked_us: 100_000, p50_us: 10_000, p95_us: 90_000} =
               stage(context, :batch_processors, :s3)
    end

    test "are apart for each pipeline", context do
      start(context)
      other = {:via, Registry, {__MODULE__, context.test}}
      processed(context.test, 1, 0, 1)
      processed(other, 2, 0, 1)

      stages = read(context).stages
      assert stages[{context.test, :processors, :default}].messages == 1
      assert stages[{other, :processors, :default}].messages == 2
    end

    test "lose no event of concurrent processes", context do
      start(context)

      1..8
      |> Task.async_stream(fn _ -> for _ <- 1..1_000, do: processed(context.test, 1, 1, 1) end)
      |> Stream.run()

      assert %{messages: 16_000, failed: 8_000} = stage(context, :processors, :default)
    end
  end

  describe "the window" do
    test "says how long the buffer has listened, up to 10 minutes", context do
      start(context)
      assert read(context).listened_ms == 0

      pass(context, 2.5)
      assert read(context).listened_ms == 2.5 * @minute

      pass(context, 60)
      # The current minute and the nine before it.
      assert read(context).listened_ms == 9.5 * @minute
    end

    test "drops what is older than 10 minutes", context do
      pid = start(context)
      processed(context.test, 1, 0, 1)
      handled(context.test, 1)
      pass(context, 5)
      processed(context.test, 1, 0, 1)
      assert stage(context, :processors, :default).messages == 2

      pass(context, 6)
      assert stage(context, :processors, :default).messages == 1

      pass(context, 10)
      assert read(context).stages == %{}

      prune(pid)
      # Only what the buffer knows of itself.
      assert :ets.info(context.name, :size) == 1
    end
  end

  describe "the limit" do
    test "is on the stages, and events of any more are only counted", context do
      pid = start(context, max_stages: 2)
      for n <- 1..5, do: processed({context.test, n}, 1, 0, 1)

      assert %{stages: stages, missed: 3} = read(context)
      assert map_size(stages) == 2

      pass(context, 20)
      prune(pid)
      processed(context.test, 1, 0, 1)
      assert stage(context, :processors, :default).messages == 1
    end

    test "is on the samples of a minute", context do
      start(context, max_samples: 10)
      handled(context.test, 1)
      size = :ets.info(context.name, :size)
      memory = :ets.info(context.name, :memory)
      for _ <- 1..1_000, do: handled(context.test, 1)

      assert :ets.info(context.name, :size) == size
      assert :ets.info(context.name, :memory) == memory
    end
  end

  describe "the handlers" do
    test "go when it stops", context do
      start(context)
      assert [_ | _] = handlers(context.name)

      stop_supervised!(BroadwayBuffer)
      assert [] = handlers(context.name)
      assert :error = BroadwayBuffer.read(context.name)
    end

    test "of a killed buffer don't write to the next one", context do
      pid = start(context)
      count = length(handlers(context.name))
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      await_restart(context.name, pid)
      assert length(handlers(context.name)) == 2 * count

      log =
        capture_log(fn ->
          processed(context.test, 1, 0, 1)
          handled(context.test, 1)
          batched(context.test, 1, 1)
          batch_processed(context.test, 1, 0, 1)
        end)

      refute log =~ "BroadwayBuffer"
      assert length(handlers(context.name)) == count
      assert stage(context, :processors, :default).messages == 1
    end

    test "stay for an event they don't know the shape of", context do
      start(context)
      count = length(handlers(context.name))

      log =
        capture_log(fn ->
          for %{event_name: event} <- handlers(context.name),
              measurements <- [%{}, %{duration: :soon}, %{duration: 1}],
              metadata <- [%{}, %{topology_name: context.test, failed_messages: :none}],
              do: :telemetry.execute(event, measurements, metadata)
        end)

      refute log =~ "BroadwayBuffer"
      assert length(handlers(context.name)) == count
    end
  end

  test "keeps its figures when it gets a message it doesn't know", context do
    pid = start(context)
    processed(context.test, 1, 0, 1)
    send(pid, {:EXIT, self(), :normal})
    send(pid, :unknown)
    :sys.get_state(pid)

    assert Process.whereis(context.name) == pid
    assert stage(context, :processors, :default).messages == 1
  end

  # The supervisor restarts it before it answers.
  defp await_restart(name, killed) do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    Supervisor.which_children(supervisor)
    refute Process.whereis(name) in [nil, killed]
  end
end
