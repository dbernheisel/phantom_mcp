defmodule Phantom.Tools.RuntimeMetricsBufferTest do
  # Only these tests emit these events, and each has a buffer of its own.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Tools.Runtime.MetricsBuffer

  @secret "s3cr3t-token"
  @minute to_timeout(minute: 1)

  defmodule Metrics do
    import Telemetry.Metrics

    def metrics do
      [
        counter("metrics_buffer_test.stop.count"),
        sum("metrics_buffer_test.stop.bytes"),
        last_value("metrics_buffer_test.stop.memory"),
        summary("metrics_buffer_test.stop.duration", tags: [:route]),
        distribution("metrics_buffer_test.stop.duration")
      ]
    end

    def duration, do: [summary("metrics_buffer_test.stop.duration", tags: [:route])]

    def masked do
      [
        counter("metrics_buffer_test.stop.count",
          tags: [:user, :route],
          tag_values: &%{&1 | user: "masked"}
        )
      ]
    end

    def broken do
      [
        counter("metrics_buffer_test.stop.bad", tags: [:a], tag_values: & &1.nope),
        counter("metrics_buffer_test.stop.count")
      ]
    end

    # A linked process leaves an :EXIT message to the buffer, which traps exits.
    def linked, do: Task.await(Task.async(&duration/0))

    def none, do: []
  end

  setup %{test: test} do
    now = :atomics.new(1, [])
    {:ok, name: test, now: now, clock: fn -> :atomics.get(now, 1) end}
  end

  defp start(context, opts \\ []) do
    opts = Keyword.merge([name: context.name, metrics: Metrics, clock: context.clock], opts)
    start_supervised!({MetricsBuffer, opts})
  end

  defp stop(measurements, metadata \\ %{route: "/a"}),
    do: :telemetry.execute([:metrics_buffer_test, :stop], measurements, metadata)

  defp pass(context, minutes), do: :atomics.add(context.now, 1, minutes * @minute)

  defp prune(pid) do
    send(pid, :prune)
    :sys.get_state(pid)
  end

  defp rows(name) do
    {:ok, %{rows: rows}} = MetricsBuffer.read(name)
    rows
  end

  defp handlers(name) do
    [:metrics_buffer_test]
    |> :telemetry.list_handlers()
    |> Enum.filter(&match?({MetricsBuffer, ^name, _}, &1.id))
  end

  # The table and the arrays its rows refer to, which aren't in the table's own size.
  defp memory(name) do
    arrays =
      for row <- :ets.tab2list(name), ref <- Tuple.to_list(row), is_reference(ref) do
        :atomics.info(ref).memory
      end

    {:ets.info(name, :size),
     :ets.info(name, :memory) * :erlang.system_info(:wordsize) + Enum.sum(arrays)}
  end

  describe "the figures" do
    test "are those of each metric's kind, with the first event's time", context do
      start(context)
      before = System.system_time(:microsecond)

      for n <- 1..100, do: stop(%{duration: n, bytes: 2, memory: n * 1.5})

      assert [counter, sum, last_value, summary, distribution] = rows(context.name)

      assert %{name: "metrics_buffer_test.stop.count", type: "counter", unit: :unit} = counter
      assert counter.tags == %{}
      assert counter.count == 100
      assert counter.first_at in before..System.system_time(:microsecond)
      refute is_map_key(counter, :sum)

      assert %{type: "sum", count: 100, sum: 200.0} = sum
      assert %{type: "last_value", count: 100, last: 150.0} = last_value

      assert %{type: "summary", tags: %{"route" => "/a"}, count: 100} = summary
      assert %{min: 1.0, avg: 50.5, p50: 50.0, p95: 95.0, max: 100.0} = summary
      assert %{type: "distribution", tags: %{}, p95: 95.0} = distribution
    end

    test "sum up the minutes, the last value from the newest", context do
      start(context)

      stop(%{duration: 10, bytes: 1, memory: 9})
      [%{first_at: first_at} | _] = rows(context.name)
      pass(context, 1)
      stop(%{duration: 30, bytes: 2, memory: 4})

      assert [%{count: 2, first_at: ^first_at}, %{sum: 3.0}, %{last: 4.0}, summary, _] =
               rows(context.name)

      assert %{min: 10.0, avg: 20.0, max: 30.0} = summary
    end

    test "lose no event of concurrent processes", context do
      start(context)

      1..8
      |> Task.async_stream(fn _ -> for _ <- 1..2_000, do: stop(%{duration: 0.5, bytes: 0.5}) end)
      |> Stream.run()

      assert [%{count: 16_000}, %{count: 16_000, sum: 8_000.0}, %{avg: 0.5}, _] =
               rows(context.name)
    end
  end

  describe "p95" do
    test "has no row before the first sample is written", context do
      start(context, metrics: {Metrics, :duration})
      stop(%{duration: 1})
      assert [%{p95: 1.0}] = rows(context.name)

      # As between the count and the sample of a minute's first event.
      [bucket] = for {{:bucket, _, _}, bucket} <- :ets.tab2list(context.name), do: bucket

      [slot] =
        for slot <- 7..:atomics.info(bucket).size, :atomics.get(bucket, slot) != -1, do: slot

      :atomics.put(bucket, slot, -1)

      assert [] = rows(context.name)
    end

    test "is nil without samples", context do
      start(context, metrics: {Metrics, :duration}, max_samples: 0)
      stop(%{duration: 1})
      assert [%{count: 1, avg: 1.0, p50: nil, p95: nil}] = rows(context.name)
    end

    test "comes from a sample of the whole minute", context do
      start(context, metrics: {Metrics, :duration}, max_samples: 200)
      for n <- 1..20_000, do: stop(%{duration: n})

      assert [row] = rows(context.name)
      assert_in_delta row.p95, 19_000, 1_200
      assert_in_delta row.p50, 10_000, 2_500
      # These count every event, not only the sampled ones.
      assert %{count: 20_000, min: 1.0, max: 20_000.0, avg: 10_000.5} = row
    end

    test "weighs each minute's sample by the minute's events", context do
      start(context, metrics: {Metrics, :duration}, max_samples: 10)
      for _ <- 1..1_000, do: stop(%{duration: 1})
      pass(context, 1)
      for _ <- 1..10, do: stop(%{duration: 100})

      assert [%{count: 1_010, p50: 1.0, p95: 1.0, max: 100.0}] = rows(context.name)
    end
  end

  describe "the window" do
    test "is the current minute and the 9 before it", context do
      start(context, metrics: {Metrics, :duration})
      stop(%{duration: 1})
      pass(context, 1)
      stop(%{duration: 2})

      pass(context, 8)
      assert [%{count: 2, min: 1.0}] = rows(context.name)
      pass(context, 1)
      assert [%{count: 1, min: 2.0}] = rows(context.name)
      pass(context, 1)
      assert [] = rows(context.name)
    end

    test "leaves nothing behind once it has passed", context do
      pid = start(context)
      empty = :ets.info(context.name, :size)
      stop(%{duration: 1, bytes: 1, memory: 1})
      assert :ets.info(context.name, :size) > empty

      pass(context, 10)
      prune(pid)
      assert :ets.info(context.name, :size) == empty
    end
  end

  describe "the bounds" do
    test "hold with more events, tag sets and minutes than it keeps", context do
      pid =
        start(context, metrics: {Metrics, :duration}, max_tag_sets: 5, max_samples: 20)

      fill = fn events ->
        for _ <- 1..10 do
          pass(context, 1)
          prune(pid)
          for n <- 1..events, route <- 1..5, do: stop(%{duration: n / 1}, %{route: route})
        end
      end

      fill.(20)
      {size, bytes} = memory(context.name)

      fill.(200)
      for route <- 6..500, do: stop(%{duration: 1.0}, %{route: route})

      assert {full_size, full_bytes} = memory(context.name)
      # One more row counts the events of the tag sets that didn't fit.
      assert full_size == size + 1
      assert_in_delta full_bytes, bytes, 1_000

      assert [_, _, _, _, _] = rows = rows(context.name)
      assert Enum.all?(rows, &(&1.count == 2_000))
    end

    test "count the events of the tag sets over the limit, for each metric", context do
      pid = start(context, max_tag_sets: 2)
      for route <- ["/a", "/b", "/c", "/c", "/a"], do: stop(%{duration: 1}, %{route: route})

      assert {:ok, %{rows: rows, missed: missed}} = MetricsBuffer.read(context.name)

      assert [%{tags: %{"route" => "/a"}, count: 2}, %{tags: %{"route" => "/b"}, count: 1}] =
               Enum.filter(rows, &(&1.type == "summary"))

      assert [%{count: 5}] = Enum.filter(rows, &(&1.type == "distribution"))

      assert missed == [
               %{name: "metrics_buffer_test.stop.duration", reason: :max_tag_sets, count: 2}
             ]

      # A tag set without events in the window makes room for another.
      pass(context, 9)
      stop(%{duration: 1}, %{route: "/a"})
      pass(context, 1)
      prune(pid)
      stop(%{duration: 1}, %{route: "/c"})

      assert {:ok, %{rows: rows, missed: []}} = MetricsBuffer.read(context.name)

      assert ["/a", "/c"] =
               for(%{type: "summary", tags: tags} <- rows, do: tags["route"]) |> Enum.sort()
    end
  end

  describe "the tags" do
    test "are the listed ones only, after tag_values", context do
      start(context, metrics: {Metrics, :masked})
      stop(%{duration: 1}, %{user: @secret, route: %{token: @secret}, params: @secret})

      assert [%{tags: tags}] = rows(context.name)
      assert tags == %{"user" => "masked", "route" => "*"}
      refute inspect(:ets.tab2list(context.name), limit: :infinity) =~ @secret
    end
  end

  describe "the handlers" do
    test "survive a metric that fails, and count its events", context do
      start(context, metrics: {Metrics, :broken})

      log =
        capture_log(fn ->
          for _ <- 1..3, do: stop(%{}, %{token: @secret})
        end)

      refute log =~ "MetricsBuffer"
      assert {:ok, %{rows: [%{count: 3}], missed: missed}} = MetricsBuffer.read(context.name)
      assert [%{name: "metrics_buffer_test.stop.bad", reason: :failed, count: 3}] = missed
    end

    test "survive numbers too large for a float, and count them as failed", context do
      pid = start(context)
      huge = Integer.pow(10, 400)

      log =
        capture_log(fn ->
          stop(%{duration: 1, bytes: huge, memory: -huge})
          for bytes <- [1.0e308, 5], do: stop(%{duration: 1, bytes: bytes, memory: 2})
        end)

      refute log =~ "MetricsBuffer"
      assert [_] = handlers(context.name)
      assert {:ok, %{rows: rows, missed: missed}} = MetricsBuffer.read(context.name)
      assert [%{count: 3}, %{count: 1, sum: 5.0}, %{count: 2, last: 2.0}, %{count: 3}, _] = rows

      assert [
               %{name: "metrics_buffer_test.stop.bytes", reason: :failed, count: 2},
               %{name: "metrics_buffer_test.stop.memory", reason: :failed, count: 1}
             ] = missed

      assert Process.alive?(pid)
    end

    test "refuse what would make a sum too large for a float over the window", context do
      start(context)

      log =
        capture_log(fn ->
          for _ <- 1..10 do
            pass(context, 1)
            for _ <- 1..20, do: stop(%{bytes: 9.0e306})
          end
        end)

      refute log =~ "MetricsBuffer"
      assert [_] = handlers(context.name)
      assert {:ok, %{rows: rows, missed: missed}} = MetricsBuffer.read(context.name)

      # Each minute has room for one of its 20.
      assert [%{count: 200}, %{type: "sum", count: 10, sum: sum}] = rows
      assert_in_delta sum, 9.0e307, 1.0e300
      assert [%{name: "metrics_buffer_test.stop.bytes", reason: :failed, count: 190}] = missed
    end

    test "are one for each event, and go when it stops", context do
      start(context)
      assert [_] = handlers(context.name)

      stop_supervised!(MetricsBuffer)
      assert [] = handlers(context.name)
      assert :error = MetricsBuffer.read(context.name)
    end

    test "of a killed buffer don't write to the next one", context do
      pid = start(context)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      await_restart(context.name, pid)
      assert [_, _] = handlers(context.name)

      log = capture_log(fn -> stop(%{duration: 1}) end)

      refute log =~ "MetricsBuffer"
      assert [_] = handlers(context.name)
      assert [%{count: 1} | _] = rows(context.name)
    end

    test "are none without metrics", context do
      start(context, metrics: {Metrics, :none})
      assert {:ok, %{rows: [], missed: []}} = MetricsBuffer.read(context.name)
    end
  end

  describe "the buffer" do
    test "keeps its figures when it gets a message it doesn't know", context do
      pid = start(context, metrics: {Metrics, :linked})
      stop(%{duration: 1})

      send(pid, {:EXIT, self(), :normal})
      send(pid, :unknown)
      :sys.get_state(pid)

      assert Process.whereis(context.name) == pid
      assert [%{count: 1}] = rows(context.name)
    end
  end

  # The supervisor restarts it before it answers.
  defp await_restart(name, killed) do
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()
    Supervisor.which_children(supervisor)
    refute Process.whereis(name) in [nil, killed]
  end
end
