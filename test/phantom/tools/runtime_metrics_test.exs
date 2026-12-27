defmodule Phantom.Tools.RuntimeMetricsTest do
  # One call listens at a time per node, and only these tests call the tool.
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.MetricsBuffer
  alias Phantom.Tools.Runtime.MetricsCollect

  @window 300
  @secret "s3cr3t-token"

  defmodule Metrics do
    import Telemetry.Metrics

    def metrics do
      [
        counter("runtime_metrics_test.stop.count"),
        sum("runtime_metrics_test.stop.bytes", tags: [:route]),
        last_value("runtime_metrics_test.vm.memory", unit: {:byte, :kilobyte}),
        summary("runtime_metrics_test.stop.duration",
          tags: [:route, :status],
          unit: {:native, :millisecond}
        ),
        distribution("runtime_metrics_test.stop.duration")
      ]
    end

    def choosy do
      [
        sum("runtime_metrics_test.stop.kept", measurement: :n, keep: &(&1.route == "/a")),
        sum("runtime_metrics_test.stop.dropped", measurement: :n, drop: &(&1.route == "/a")),
        sum("runtime_metrics_test.stop.kept_2",
          measurement: :n,
          keep: &(&1.route == "/a" and &2.n > 1)
        ),
        sum("runtime_metrics_test.stop.unary", measurement: &(&1.n * 10)),
        sum("runtime_metrics_test.stop.binary", measurement: &(&1.n + &2.extra))
      ]
    end

    def tagged do
      [
        counter("runtime_metrics_test.stop.count",
          tags: [:value, :missing],
          tag_values: &Map.take(&1, [:value])
        )
      ]
    end

    def tagged_by_function do
      [
        counter("runtime_metrics_test.stop.count",
          tags: &%{:route => &1.route, "user" => &1.user}
        ),
        counter("runtime_metrics_test.stop.bad", tags: fn _metadata -> :not_a_map end)
      ]
    end

    def not_metrics, do: [%{name: [:a], token: "s3cr3t-token"}]
    def not_a_list, do: %{token: "s3cr3t-token"}

    def broken do
      [
        counter("runtime_metrics_test.stop.bad_tags", tags: [:a], tag_values: & &1.nope),
        sum("runtime_metrics_test.stop.bad_measurement",
          measurement: fn _ -> raise "s3cr3t-token" end
        ),
        sum("runtime_metrics_test.stop.bad_value", measurement: :text),
        counter("runtime_metrics_test.stop.count")
      ]
    end

    def raises, do: raise("s3cr3t-token")
    def exits, do: exit(:"s3cr3t-token")
    def hangs, do: Process.sleep(:infinity)

    # As after a code reload: the same function returns another list.
    def changing, do: apply(__MODULE__, :persistent_term.get({__MODULE__, :changing}), [])

    def routes_and_emails,
      do: [counter("runtime_metrics_test.stop.count", tags: [:route, :email])]

    def without_emails, do: [counter("runtime_metrics_test.stop.count", tags: [:route])]

    def masked_emails do
      [
        counter("runtime_metrics_test.stop.count",
          tags: [:route, :email],
          tag_values: &%{&1 | email: "masked"}
        )
      ]
    end

    def with_bytes, do: [sum("runtime_metrics_test.stop.bytes") | routes_and_emails()]

    def crowded,
      do: [
        counter("runtime_metrics_test.stop.a", tags: [:id]),
        counter("runtime_metrics_test.stop.b")
      ]
  end

  defmodule History do
    @t 1_700_000_000_000_000

    def fixed(metric, extra) do
      if List.last(metric.name) == :duration and metric.tags != [] do
        # Not in order, as the callback doesn't promise one.
        [
          %{label: "/a 200", measurement: 30.0, time: @t + 2_000_000},
          %{label: "/a 200", measurement: 10.0, time: @t},
          %{label: extra, measurement: 5, time: @t + 1_000_000},
          %{label: nil, measurement: 7, time: @t}
        ]
      else
        []
      end
    end

    def last(_metric) do
      for n <- [2, 3, 1], do: %{label: nil, measurement: n, time: @t + n}
    end

    def garbage(%{name: [_, _, :count]}), do: :not_a_list

    def garbage(%{name: [_, _, :bytes]}) do
      [
        :nope,
        %{label: nil, measurement: nil, time: @t},
        %{label: nil, measurement: 1, time: nil},
        %{label: %{a: 1}, measurement: 2, time: @t}
      ]
    end

    def garbage(%{name: [_, _, :memory]}), do: raise("s3cr3t-token")
    def garbage(_metric), do: []

    def hangs(%{name: [_, _, :bytes]}), do: Process.sleep(:infinity)
    def hangs(_metric), do: [%{label: nil, measurement: 1, time: @t}]
  end

  defmodule Router do
    use Phantom.Router, name: "RuntimeMetrics", vsn: "1.0"

    mount_runtime_tools only: [
                          runtime_metrics: [
                            metrics: Phantom.Tools.RuntimeMetricsTest.Metrics,
                            metrics_history:
                              {Phantom.Tools.RuntimeMetricsTest.History, :fixed, ["/b 500"]}
                          ]
                        ]
  end

  import ExUnit.CaptureLog
  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    {:ok, session: build_session(Router)}
  end

  defp call(session, args, opts) do
    opts = Keyword.put_new(opts, :metrics, Metrics)

    {:reply, %{structuredContent: content}, _session} =
      Runtime.runtime_metrics(Map.put_new(args, "window_ms", @window), session, opts)

    content
  end

  # Calls the tool and runs `emit` while its window is held open.
  defp metrics(session, args \\ %{}, opts \\ [], emit),
    do: in_window(fn -> call(session, args, opts) end, emit, 10)

  defp in_window(call, emit, tries) do
    task = Task.async(call)

    case hold_window(task) do
      :held ->
        try do
          emit.()
        after
          :sys.resume(MetricsCollect)
        end

        Task.await(task, to_timeout(second: 10))

      {:missed, result} when tries == 1 ->
        flunk("no window to hold: #{inspect(result)}")

      {:missed, _result} ->
        in_window(call, emit, tries - 1)
    end
  end

  # A suspended window can't detach its handlers when its time is up, so a slow
  # machine can't close it on `emit`. It can still be stopped once detached,
  # hence the look at the handlers after it's suspended.
  defp hold_window(task) do
    with true <- suspended?(), [_ | _] <- attached() do
      :held
    else
      _not_open ->
        case Task.yield(task, 5) do
          {:ok, result} -> {:missed, result}
          nil -> hold_window(task)
        end
    end
  end

  defp suspended? do
    :sys.suspend(MetricsCollect) == :ok
  catch
    :exit, _not_running -> false
  end

  defp attached,
    do: Enum.filter(:telemetry.list_handlers([]), &match?({MetricsCollect, _}, &1.id))

  defp await_attached, do: await(fn -> attached() != [] end)

  defp await_detached,
    do: await(fn -> attached() == [] and Process.whereis(MetricsCollect) == nil end)

  defp await(fun, tries \\ 400) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the handlers never changed: #{inspect(attached())}")
      true -> Process.sleep(5) && await(fun, tries - 1)
    end
  end

  defp stop(measurements, metadata \\ %{}),
    do: :telemetry.execute([:runtime_metrics_test, :stop], measurements, metadata)

  defp ms(ms), do: System.convert_time_unit(ms, :millisecond, :native)
  defp rows(result, name), do: Enum.filter(result.rows, &(&1.name == name))

  defp collect_opts(opts \\ %{}) do
    Map.merge(
      %{
        metrics: {Metrics, :metrics},
        metrics_history: nil,
        metrics_buffer: MetricsBuffer,
        name: nil,
        window_ms: 60_000,
        max_events: 10,
        limit: 10,
        timeout: 5_000
      },
      opts
    )
  end

  describe "the window" do
    test "summarizes each metric by its type and tags", %{session: session} do
      result =
        metrics(session, fn ->
          for n <- 1..100 do
            stop(%{duration: ms(n), bytes: 2}, %{route: "/a", status: 200, token: @secret})
          end

          stop(%{duration: ms(500), bytes: 7}, %{route: "/b", status: 500})

          for bytes <- [1_000, 3_000],
              do: :telemetry.execute([:runtime_metrics_test, :vm], %{memory: bytes}, %{})
        end)

      node = to_string(node())

      # Counts events, whether or not they have the measurement it's named for.
      assert rows(result, "runtime_metrics_test.stop.count") == [
               %{
                 node: node,
                 name: "runtime_metrics_test.stop.count",
                 type: "counter",
                 unit: "unit",
                 source: "window",
                 tags: %{},
                 count: 101
               }
             ]

      assert [%{type: "sum", tags: %{"route" => "/a"}, count: 100, sum: 200}, %{sum: 7}] =
               rows(result, "runtime_metrics_test.stop.bytes")

      assert [%{type: "last_value", unit: "kilobyte", count: 2, last: 3.0}] =
               rows(result, "runtime_metrics_test.vm.memory")

      # The busiest tags of each metric first, then the next busiest.
      assert [summary, distribution, slow] = rows(result, "runtime_metrics_test.stop.duration")

      assert %{type: "summary", unit: "millisecond", count: 100} = summary
      assert summary.tags == %{"route" => "/a", "status" => 200}
      assert_in_delta summary.min, 1, 0.001
      assert_in_delta summary.avg, 50.5, 0.001
      assert_in_delta summary.p50, 50, 0.001
      assert_in_delta summary.p95, 95, 0.001
      assert_in_delta summary.max, 100, 0.001
      assert %{count: 1, tags: %{"status" => 500}} = slow
      assert %{type: "distribution", count: 101} = distribution
      assert distribution.tags == %{}

      assert %{errors: [], notes: [], truncated: false} = result
      refute JSON.encode!(result) =~ @secret
    end

    test "follows keep, drop and measurement functions, and skips a missing measurement",
         %{session: session} do
      result =
        metrics(session, %{}, [metrics: {Metrics, :choosy}], fn ->
          stop(%{n: 1}, %{route: "/a", extra: 100})
          stop(%{n: 2}, %{route: "/a", extra: 100})
          stop(%{n: 4}, %{route: "/b", extra: 100})
          stop(%{n: nil}, %{route: "/none"})
        end)

      sums = Map.new(result.rows, &{List.last(String.split(&1.name, ".")), {&1.count, &1.sum}})

      assert %{"kept" => {2, 3}, "dropped" => {1, 4}, "unary" => {3, 70}, "binary" => {3, 307}} =
               sums

      assert sums["kept_2"] == {1, 2}
    end

    test "keeps short tag values only", %{session: session} do
      values = [
        :atom,
        MyApp.Worker,
        nil,
        1.5,
        ~D[2026-12-23],
        String.duplicate("a", 256),
        %{token: @secret},
        {:token, @secret},
        self()
      ]

      result =
        metrics(session, %{}, [metrics: {Metrics, :tagged}], fn ->
          for value <- values, do: stop(%{}, %{value: value})
        end)

      shown = Map.new(result.rows, &{&1.tags, &1.count})

      assert shown == %{
               %{"value" => "atom"} => 1,
               %{"value" => "MyApp.Worker"} => 1,
               %{"value" => nil} => 1,
               %{"value" => 1.5} => 1,
               %{"value" => "2026-12-23"} => 1,
               %{"value" => "*"} => 4
             }

      refute JSON.encode!(result) =~ @secret
    end

    test "takes the tags a function returns, and keeps short values only", %{session: session} do
      result =
        metrics(session, %{}, [metrics: {Metrics, :tagged_by_function}], fn ->
          for user <- [%{token: @secret}, 7, 7], do: stop(%{}, %{route: "/a", user: user})
        end)

      assert [
               %{tags: %{"route" => "/a", "user" => 7}, count: 2},
               %{tags: %{"route" => "/a", "user" => "*"}, count: 1}
             ] = rows(result, "runtime_metrics_test.stop.count")

      assert [note] = result.notes
      assert note =~ "runtime_metrics_test.stop.bad (3)"
      refute JSON.encode!(result) =~ @secret
    end

    test "a metric that fails to read an event doesn't cost the others", %{session: session} do
      log =
        capture_log(fn ->
          result =
            metrics(session, %{}, [metrics: {Metrics, :broken}], fn ->
              for _ <- 1..3, do: stop(%{text: @secret}, %{})
              assert [_ | _] = attached()
            end)

          assert [%{name: "runtime_metrics_test.stop.count", count: 3}] = result.rows
          assert [note] = result.notes

          for name <- ~w[bad_tags bad_measurement bad_value],
              do: assert(note =~ "runtime_metrics_test.stop.#{name} (3)")

          refute JSON.encode!(result) =~ @secret
        end)

      refute log =~ "MetricsCollect"
    end

    test "names the metrics without events", %{session: session} do
      result = metrics(session, fn -> stop(%{duration: 1}, %{}) end)

      assert [note] = result.notes
      assert note =~ "No events"
      assert note =~ "runtime_metrics_test.vm.memory"
      assert note =~ "runtime_metrics_test.stop.bytes"
      refute note =~ "duration"
    end

    test "is capped by max_window_ms, which is the default up to 10 seconds",
         %{session: session} do
      result = call(session, %{"window_ms" => 60_000}, max_window_ms: 20)
      assert "window_ms was cut to 20." in result.notes

      {microseconds, _} =
        :timer.tc(fn ->
          Runtime.runtime_metrics(%{}, session, metrics: Metrics, max_window_ms: 20)
        end)

      assert microseconds < 5_000_000
    end

    test "stops at max_events", %{session: session} do
      opts = [max_events: 3, max_window_ms: 60_000]

      result =
        metrics(session, %{"window_ms" => 60_000, "name" => "stop.count"}, opts, fn ->
          for _ <- 1..10, do: stop(%{})
        end)

      assert [%{count: 3}] = result.rows
      assert result.truncated
      assert Enum.any?(result.notes, &(&1 =~ ~r/Stopped after 3 measurements, \d+ ms/))
    end

    test "runs one at a time on a node", %{session: session} do
      metrics(session, fn ->
        assert %{rows: [], notes: [note]} = call(session, %{"window_ms" => 1}, [])
        assert note =~ "runtime_metrics is already listening"
      end)
    end

    test "shows every metric before more of one's tags", %{session: session} do
      result =
        metrics(session, %{"limit" => 3}, [metrics: {Metrics, :crowded}], fn ->
          for id <- 1..20, _ <- 1..id, do: stop(%{}, %{id: id})
        end)

      assert [
               %{name: "runtime_metrics_test.stop.a", tags: %{"id" => 20}},
               %{name: "runtime_metrics_test.stop.b", count: 210},
               %{name: "runtime_metrics_test.stop.a", tags: %{"id" => 19}}
             ] = result.rows

      assert result.truncated
      assert "Showing 3 of 21 rows." in result.notes
      refute Enum.any?(result.rows, &is_map_key(&1, :rank))
    end

    test "listens only to metrics whose name contains name", %{session: session} do
      result =
        metrics(session, %{"name" => "vm.mem"}, [], fn ->
          assert [%{event_name: [:runtime_metrics_test, :vm]}] = attached()
          :telemetry.execute([:runtime_metrics_test, :vm], %{memory: 1_000}, %{})
        end)

      assert [%{name: "runtime_metrics_test.vm.memory"}] = result.rows

      assert %{rows: [], notes: [note]} = call(session, %{"name" => "nope"}, [])
      assert note =~ "No metric"
    end
  end

  describe "the handlers are detached" do
    test "after success", %{session: session} do
      metrics(session, fn -> assert [_ | _] = attached() end)
      assert attached() == []
    end

    @tag :capture_log
    test "when the collector is killed or crashes" do
      for reason <- [:kill, :boom] do
        collector = spawn(fn -> MetricsCollect.metrics(collect_opts()) end)
        await_attached()
        Process.exit(collector, reason)
        await_detached()
      end
    end

    test "when the call times out" do
      opts = collect_opts(%{window_ms: 200})

      assert_raise ErlangError, ~r/timeout/, fn ->
        :erpc.call(node(), MetricsCollect, :metrics, [opts], 50)
      end

      await_detached()
    end

    test "and the call answers when the metrics function fails", %{session: session} do
      for {function, error} <- [
            raises: "raised RuntimeError",
            exits: "exited",
            not_metrics: "returned something else than a list of Telemetry.Metrics",
            not_a_list: "returned something else than a list of Telemetry.Metrics"
          ] do
        assert %{rows: [], errors: [%{error: message}]} =
                 result = call(session, %{}, metrics: {Metrics, function})

        assert message =~ "Metrics.#{function}/0 #{error}"
        refute JSON.encode!(result) =~ @secret
        assert attached() == []
      end

      assert %{rows: [], errors: [%{error: message}]} =
               call(session, %{}, metrics: {Metrics, :hangs}, timeout: 1_000)

      assert message =~ "timed out"
      assert attached() == []
    end
  end

  test "says how to configure it without metrics", %{session: session} do
    assert %{rows: [], errors: [], notes: [note]} = call(session, %{}, metrics: nil)
    assert note =~ "metrics: MyAppWeb.Telemetry"
  end

  describe "metrics_history" do
    test "adds its measurements, summarized by label", %{session: session} do
      result = call(session, %{"window_ms" => 1}, metrics_history: {History, :fixed, ["/b 500"]})

      assert [all, _, _] = rows(result, "runtime_metrics_test.stop.duration")

      assert %{
               type: "summary",
               unit: "millisecond",
               source: "history",
               label: "/a 200",
               count: 2,
               min: 10.0,
               avg: 20.0,
               max: 30.0,
               first_at: "2023-11-14T22:13:20.000000Z",
               last_at: "2023-11-14T22:13:22.000000Z"
             } = all

      labels = result.rows |> Enum.map(& &1.label) |> Enum.sort()
      assert labels == [nil, "/a 200", "/b 500"]
    end

    test "is read by time, the newest up to max_events", %{session: session} do
      opts = [metrics_history: {History, :last, []}, max_events: 2]
      result = call(session, %{"window_ms" => 1, "name" => "vm.memory"}, opts)

      assert [%{count: 2, last: 3}] = result.rows
      assert result.truncated
      assert Enum.any?(result.notes, &(&1 =~ "latest 2"))
    end

    test "that fails for a metric is noted and doesn't cost the others", %{session: session} do
      result =
        metrics(session, %{}, [metrics_history: {History, :garbage, []}], fn ->
          stop(%{duration: 1, bytes: 1}, %{route: "/a"})
        end)

      assert %{source: "history", label: "*", sum: 2} =
               Enum.find(result.rows, &(&1.name =~ "bytes" and &1.source == "history"))

      assert Enum.any?(result.rows, &(&1.source == "window"))
      assert note = Enum.find(result.notes, &(&1 =~ "metrics_history"))
      assert note =~ "runtime_metrics_test.stop.count (returned no list)"
      assert note =~ "runtime_metrics_test.vm.memory (raised RuntimeError)"
      refute JSON.encode!(result) =~ @secret
    end

    test "that hangs is stopped within the timeout, and the window still runs",
         %{session: session} do
      result =
        metrics(session, %{}, [metrics_history: {History, :hangs, []}, timeout: 2_000], fn ->
          stop(%{duration: 1, bytes: 1}, %{route: "/a"})
        end)

      assert result.errors == []
      assert %{count: 1} = Enum.find(result.rows, &(&1.source == "history"))
      assert Enum.any?(result.rows, &(&1.source == "window"))
      assert note = Enum.find(result.notes, &(&1 =~ "metrics_history"))
      assert note =~ "runtime_metrics_test.stop.bytes (timed out)"
    end
  end

  describe "with a MetricsBuffer" do
    setup %{test: name}, do: {:ok, buffer: name}

    defp start_buffer(name, opts \\ []),
      do: start_supervised!({MetricsBuffer, Keyword.merge([name: name, metrics: Metrics], opts)})

    # Its window is far longer than the test waits, so listening fails the test.
    defp read_at_once(buffer, args \\ %{}, opts \\ []) do
      args = Map.put(args, "window_ms", 10_000)
      defaults = [metrics: Metrics, metrics_buffer: buffer]
      task = Task.async(fn -> Runtime.metrics(args, Keyword.merge(defaults, opts)) end)
      {:ok, result} = Task.await(task)
      result
    end

    test "returns at once what the buffer keeps", %{buffer: buffer} do
      start_buffer(buffer)

      for n <- 1..100,
          do: stop(%{duration: ms(n), bytes: 2}, %{route: "/a", status: 200, token: @secret})

      stop(%{duration: ms(500), bytes: 7}, %{route: "/b", status: 500})
      :telemetry.execute([:runtime_metrics_test, :vm], %{memory: 2_500}, %{})

      result = read_at_once(buffer)

      assert [%{first_at: first_at} = counter] = rows(result, "runtime_metrics_test.stop.count")

      assert Map.delete(counter, :first_at) == %{
               node: to_string(node()),
               name: "runtime_metrics_test.stop.count",
               type: "counter",
               unit: "unit",
               source: "buffer",
               tags: %{},
               count: 101
             }

      assert {:ok, first_at, 0} = DateTime.from_iso8601(first_at)
      assert DateTime.diff(DateTime.utc_now(), first_at) in 0..60

      # Whole numbers as when it listens, though the buffer keeps floats.
      assert [%{tags: %{"route" => "/a"}, count: 100, sum: 200}, %{sum: 7}] =
               rows(result, "runtime_metrics_test.stop.bytes")

      assert [%{type: "last_value", last: 2.5}] = rows(result, "runtime_metrics_test.vm.memory")

      assert [summary, %{type: "distribution", count: 101}, slow] =
               rows(result, "runtime_metrics_test.stop.duration")

      assert %{type: "summary", count: 100, tags: %{"route" => "/a", "status" => 200}} = summary
      assert_in_delta summary.min, 1, 0.001
      assert_in_delta summary.avg, 50.5, 0.001
      assert_in_delta summary.p50, 50, 0.001
      assert_in_delta summary.p95, 95, 0.001
      assert_in_delta summary.max, 100, 0.001
      assert %{count: 1, tags: %{"status" => 500}} = slow

      assert %{errors: [], notes: [], truncated: false} = result
      refute JSON.encode!(result) =~ @secret
    end

    test "answers while another call listens", %{session: session, buffer: buffer} do
      start_buffer(buffer)

      metrics(session, fn ->
        stop(%{})
        assert [%{source: "buffer", count: 1}] = read_at_once(buffer).rows
      end)
    end

    test "names the metrics without events, and reads only those with name", %{buffer: buffer} do
      # The same function as the tool's, which names its module only.
      start_buffer(buffer, metrics: {Metrics, :metrics})
      stop(%{duration: 1, bytes: 1})

      assert [note] = read_at_once(buffer).notes
      assert note =~ "No events"
      assert note =~ "in the last 10 minutes"
      assert note =~ "runtime_metrics_test.vm.memory"
      refute note =~ "runtime_metrics_test.stop"

      assert %{rows: [%{name: "runtime_metrics_test.stop.bytes"}], notes: []} =
               read_at_once(buffer, %{"name" => "stop.bytes"})

      assert %{rows: [], notes: [note]} = read_at_once(buffer, %{"name" => "nope"})
      assert note =~ "No metric"
    end

    test "shows every metric before more of one's tags", %{buffer: buffer} do
      start_buffer(buffer, metrics: {Metrics, :crowded})
      for id <- 1..20, _ <- 1..id, do: stop(%{}, %{id: id})

      result = read_at_once(buffer, %{"limit" => 3}, metrics: {Metrics, :crowded})

      assert [
               %{name: "runtime_metrics_test.stop.a", tags: %{"id" => 20}},
               %{name: "runtime_metrics_test.stop.b", count: 210},
               %{name: "runtime_metrics_test.stop.a", tags: %{"id" => 19}}
             ] = result.rows

      assert "Showing 3 of 21 rows." in result.notes
      refute Enum.any?(result.rows, &is_map_key(&1, :rank))
    end

    test "counts the events that the buffer didn't measure", %{buffer: buffer} do
      start_buffer(buffer, metrics: {Metrics, :broken})
      for _ <- 1..3, do: stop(%{text: @secret})

      result = read_at_once(buffer, %{}, metrics: {Metrics, :broken})
      assert %{rows: [%{count: 3}], notes: [note], truncated: false} = result

      for name <- ~w[bad_tags bad_measurement bad_value],
          do: assert(note =~ "runtime_metrics_test.stop.#{name} (3)")

      refute JSON.encode!(result) =~ @secret
    end

    test "says when the buffer had no room for more tags", %{buffer: buffer} do
      start_buffer(buffer, metrics: {Metrics, :crowded}, max_tag_sets: 2)
      for id <- 1..5, do: stop(%{}, %{id: id})

      result = read_at_once(buffer, %{}, metrics: {Metrics, :crowded})
      assert %{rows: [_, _, _], total: 3, truncated: true} = result
      assert note = Enum.find(result.notes, &(&1 =~ ":max_tag_sets"))
      assert note =~ "runtime_metrics_test.stop.a (3)"
      refute note =~ "runtime_metrics_test.stop.b"

      result = read_at_once(buffer, %{"name" => "stop.b"}, metrics: {Metrics, :crowded})
      assert %{rows: [%{count: 5}], notes: [], truncated: false} = result
    end

    test "keeps the rows of metrics_history", %{buffer: buffer} do
      start_buffer(buffer)
      stop(%{duration: ms(1)}, %{route: "/a", status: 200})

      result = read_at_once(buffer, %{}, metrics_history: {History, :fixed, ["/b 500"]})
      sources = Enum.frequencies_by(result.rows, & &1.source)
      assert sources == %{"buffer" => 3, "history" => 3}

      assert %{count: 2, avg: 20.0, last_at: "2023-11-14T22:13:22.000000Z"} =
               Enum.find(result.rows, &(&1[:label] == "/a 200"))
    end

    # The buffer's list can have tags that the tool's leaves out for the model.
    test "of another list listens, and says so", %{session: session, buffer: buffer} do
      start_buffer(buffer, metrics: {Metrics, :tagged})

      result =
        metrics(session, %{}, [metrics_buffer: buffer], fn ->
          stop(%{duration: 1, bytes: 1}, %{value: @secret})
        end)

      assert [_ | _] = result.rows
      assert Enum.all?(result.rows, &(&1.source == "window"))
      assert Enum.any?(result.notes, &(&1 =~ "MetricsBuffer on #{node()} keeps other metrics"))
      refute JSON.encode!(result) =~ @secret
    end

    # Each changes one thing, so that no other difference makes it listen.
    for {change, function, shown} <- [
          {"a tag less", :without_emails, [%{tags: %{"route" => "/a"}, count: 1}]},
          {"a mask", :masked_emails,
           [%{tags: %{"route" => "/a", "email" => "masked"}, count: 1}]},
          {"a metric more", :with_bytes,
           [
             %{tags: %{}, count: 1, sum: 5},
             %{tags: %{"route" => "/a", "email" => "me"}, count: 1}
           ]}
        ] do
      test "whose list has #{change} since it started listens, and says to restart it",
           %{session: session, buffer: buffer} do
        key = {Metrics, :changing}
        on_exit(fn -> :persistent_term.erase(key) end)
        :persistent_term.put(key, :routes_and_emails)
        start_buffer(buffer, metrics: {Metrics, :changing})
        :persistent_term.put(key, unquote(function))
        stop(%{bytes: 1}, %{route: "/a", email: "old"})

        result =
          metrics(session, %{}, [metrics: {Metrics, :changing}, metrics_buffer: buffer], fn ->
            stop(%{bytes: 5}, %{route: "/a", email: "me"})
          end)

        assert Enum.all?(result.rows, &(&1.source == "window"))
        shown = Enum.map(result.rows, &Map.take(&1, [:tags, :count, :sum]))
        assert shown == unquote(Macro.escape(shown))
        assert [note] = result.notes
        assert note =~ "restart it"
      end
    end

    test "that is still starting listens", %{session: session, buffer: buffer} do
      # Its table is there before what it keeps.
      :ets.new(buffer, [:named_table, :public])
      result = metrics(session, %{}, [metrics_buffer: buffer], fn -> stop(%{}) end)
      assert %{rows: [%{source: "window", count: 1}], errors: []} = result
    end

    # No other test on this node reads a buffer by the default name.
    test "is found by its default name" do
      start_supervised!({MetricsBuffer, metrics: Metrics})
      stop(%{duration: 1})
      task = Task.async(fn -> Runtime.metrics(%{"name" => "stop.count"}, metrics: Metrics) end)
      assert {:ok, %{rows: [%{source: "buffer", count: 1}], notes: []}} = Task.await(task)
    end

    test "that isn't running listens", %{session: session, buffer: buffer} do
      result = metrics(session, %{}, [metrics_buffer: buffer], fn -> stop(%{}) end)
      assert [%{source: "window", count: 1}] = result.rows
      refute Enum.any?(result.notes, &(&1 =~ "MetricsBuffer"))
    end

    test "isn't read without metrics", %{buffer: buffer} do
      start_buffer(buffer)
      stop(%{duration: 1})
      assert %{rows: [], notes: [note]} = read_at_once(buffer, %{}, metrics: nil)
      assert note =~ "metrics: MyAppWeb.Telemetry"
    end
  end

  test "is called through the router", %{session: session} do
    assert %{structuredContent: %{rows: [_, _, _], errors: [], truncated: false}} =
             call_tool(session, :runtime_metrics, %{window_ms: 1})
  end
end
