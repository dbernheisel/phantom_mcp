defmodule Phantom.Tools.RuntimeBroadwayTest do
  # Each test's pipelines are named after it, and it asks for those only.
  use ExUnit.Case, async: true, group: :broadway

  alias Phantom.Test.BroadwayPipeline
  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.BroadwayBuffer

  defmodule Router do
    use Phantom.Router, name: "RuntimeBroadway", vsn: "1.0"

    mount_runtime_tools only: [:runtime_broadway], broadway_buffer: :broadway_tool_test_buffer
  end

  import Phantom.Test

  @moduletag :capture_log
  @marker "m4rk3r-in-a-message"

  setup %{test: test} do
    {:ok, pipeline: Module.concat(__MODULE__, "P#{:erlang.phash2(test)}")}
  end

  defp start_pipeline(name, opts \\ []),
    do: start_supervised!({BroadwayPipeline, BroadwayPipeline.options(name, opts)})

  defp start_buffer(%{test: test}) do
    start_supervised!({BroadwayBuffer, name: test})
    [broadway_buffer: test]
  end

  defp read(name, opts \\ []) do
    {:ok, result} = Runtime.broadway(%{"pipeline" => to_filter(name)}, opts)
    result
  end

  defp to_filter(name) when is_atom(name), do: inspect(name)
  defp to_filter(name), do: name

  # Sends each message on its own and waits until the pipeline acked them all.
  defp send_messages(pipeline, messages) do
    for data <- messages do
      ref = Broadway.test_message(pipeline, data, metadata: %{note: @marker})
      assert_receive {:ack, ^ref, _successful, _failed}, 2_000
    end
  end

  # A stage's last event comes after the ack.
  defp eventually(fun, tries \\ 300) do
    cond do
      result = fun.() -> result
      tries > 0 -> receive after: (10 -> eventually(fun, tries - 1))
      true -> flunk("condition never held")
    end
  end

  test "lists a pipeline's stages in the order of its messages, with their processes and options",
       %{pipeline: pipeline} do
    start_pipeline(pipeline,
      producer: [
        module: {Broadway.DummyProducer, []},
        concurrency: 2,
        rate_limiting: [allowed_messages: 50, interval: 1_000]
      ]
    )

    name = inspect(pipeline)
    node = to_string(node())

    assert %{rows: [row], total: 1, errors: []} = read(pipeline)
    assert %{pipeline: ^name, node: ^node, process_count: 10, message_queue_len: 0} = row

    assert [producers, processors, batcher, batch_processors, s3, s3_processors] = row.stages

    assert %{stage: "producers", key: nil, concurrency: 2, process_count: 2} = producers

    assert producers.options == %{
             module: "Broadway.DummyProducer",
             allowed_messages: 50,
             interval_ms: 1_000
           }

    assert %{stage: "processors", key: "default", concurrency: 2, process_count: 2} = processors
    assert processors.options == %{max_demand: 4}

    assert %{stage: "batcher", key: "default", concurrency: 1, process_count: 1} = batcher
    assert batcher.options == %{batch_size: 5, batch_timeout_ms: 10}

    assert %{stage: "batch_processors", key: "default", process_count: 3, options: options} =
             batch_processors

    assert options == %{}
    assert %{stage: "batcher", key: "s3", options: %{batch_size: 2}} = s3
    assert %{stage: "batch_processors", key: "s3", process_count: 1} = s3_processors
  end

  test "a pipeline without batchers has no stages after its processors", %{pipeline: pipeline} do
    start_pipeline(pipeline, batchers: [])
    assert %{rows: [%{stages: [%{stage: "producers"}, %{stage: "processors"}]}]} = read(pipeline)
  end

  test "shows functions among the options as what they do", %{pipeline: pipeline} do
    start_pipeline(pipeline,
      partition_by: &:erlang.phash2(&1.data),
      batchers: [
        default: [batch_size: {0, fn _message, acc -> {:emit, acc} end}, max_demand: 7]
      ]
    )

    assert %{rows: [%{stages: [_, processors, batcher, _]}]} = read(pipeline)
    assert processors.options == %{max_demand: 4, partitioned: true}

    assert batcher.options == %{
             batch_size: "function",
             batch_timeout_ms: 1_000,
             max_demand: 7,
             partitioned: true
           }
  end

  test "reads a pipeline whose name isn't an atom", %{pipeline: pipeline} = context do
    registry = Module.concat(pipeline, Registry)
    start_supervised!({Registry, keys: :unique, name: registry})
    name = {:via, Registry, {registry, "tenant"}}
    start_pipeline(name)
    opts = start_buffer(context)
    send_messages(name, [:ok])

    row =
      eventually(fn ->
        %{rows: [row]} = read(inspect(registry), opts)
        row.messages_per_min == 1.0 && row
      end)

    assert row.pipeline == inspect(name)
    assert row.process_count == 9
    assert Enum.map(row.stages, & &1.process_count) == [1, 2, 1, 3, 1, 1]
  end

  test "counts the messages waiting for a stage", %{pipeline: pipeline} do
    start_pipeline(pipeline)
    busy = Process.whereis(:"#{pipeline}.Broadway.Batcher_s3")
    :sys.suspend(busy)
    for _ <- 1..3, do: send(busy, :unknown)

    assert %{rows: [%{message_queue_len: 3, stages: stages}]} = read(pipeline)
    assert [0, 0, 0, 0, 3, 0] = Enum.map(stages, & &1.message_queue_len)
    :sys.resume(busy)
  end

  test "has throughput, failures and times from the buffer", %{pipeline: pipeline} = context do
    start_pipeline(pipeline)
    opts = start_buffer(context)
    send_messages(pipeline, [:ok, :ok, :ok, {:fail, 1}, {:raise, 1}, {:s3, 1}])

    row =
      eventually(fn ->
        %{rows: [row]} = read(pipeline, opts)
        row.failed == 3 && row
      end)

    # Under a minute of listening counts as one.
    assert %{messages: 6, messages_per_min: 6.0, failed_per_min: 3.0} = row
    assert [producers, processors, batcher, batch_processors, s3, s3_processors] = row.stages

    assert %{messages: nil, messages_per_min: nil, failed: nil, p95_us: nil, busy: nil} =
             producers

    # A message that raises has failed once, not twice.
    assert %{messages: 6, failed: 2, messages_per_min: 6.0, failed_per_min: 2.0} = processors
    assert processors.p50_us <= processors.p95_us
    assert processors.busy >= 0.0 and processors.busy <= 1.0

    assert %{messages: 3, failed: nil, p95_us: nil, busy: busy} = batcher
    assert is_float(busy)
    assert %{messages: 3, failed: 0, p95_us: p95} = batch_processors
    assert is_number(p95)
    assert %{messages: 1} = s3
    assert %{messages: 1, failed: 1, failed_per_min: 1.0} = s3_processors
  end

  test "without a buffer has the stages, and a note on how to add it", %{pipeline: pipeline} do
    start_pipeline(pipeline)

    assert %{rows: [row], notes: [note]} = read(pipeline, broadway_buffer: :no_such_buffer)
    assert %{process_count: 9, messages: nil, messages_per_min: nil, failed_per_min: nil} = row
    assert Enum.all?(row.stages, &(&1.messages == nil and &1.busy == nil))
    assert note =~ "No :no_such_buffer runs on #{node()}"
    assert note =~ "Phantom.Tools.Runtime.BroadwayBuffer"
  end

  test "ranks the pipelines that fail most first, and cuts them", %{pipeline: base} = context do
    [quiet, failing] = for name <- ["Quiet", "Failing"], do: Module.concat(base, name)
    for name <- [quiet, failing], do: start_pipeline(name)
    opts = start_buffer(context)
    send_messages(quiet, [:ok, :ok])
    send_messages(failing, [{:fail, 1}])

    eventually(fn -> Enum.any?(read(base, opts).rows, &(&1.failed == 1)) end)
    names = Enum.map(read(base, opts).rows, & &1.pipeline)
    assert names == [inspect(failing), inspect(quiet)]

    assert {:ok, %{rows: [%{pipeline: name}], total: 2, truncated: true}} =
             Runtime.broadway(%{"pipeline" => inspect(base), "limit" => 1}, opts)

    assert name == inspect(failing)
  end

  test "says when no pipeline runs, or none has the name" do
    assert %{rows: [], notes: [note]} = read("NoSuchPipeline")
    assert note =~ "No pipeline's name contains NoSuchPipeline on #{node()}"
  end

  test "a pipeline that doesn't answer has an error, and the others their stages",
       %{pipeline: base} do
    [stuck, fine] = for name <- ["Stuck", "Fine"], do: Module.concat(base, name)
    for name <- [stuck, fine], do: start_pipeline(name)
    supervisor = Process.whereis(:"#{stuck}.Broadway.ProcessorSupervisor")
    :sys.suspend(supervisor)

    rows = Map.new(read(base, timeout: 1_000).rows, &{&1.pipeline, &1})

    assert %{error: "didn't answer", process_count: nil, stages: stages} = rows[inspect(stuck)]
    assert [%{stage: "producers", concurrency: 1, process_count: nil} | _] = stages
    assert %{error: nil, process_count: 9} = rows[inspect(fine)]
    :sys.resume(supervisor)
  end

  test "never returns a message, its metadata, the context or the producer's options",
       %{pipeline: pipeline} do
    start_pipeline(pipeline,
      context: %{secret: @marker},
      producer: [module: {Broadway.DummyProducer, [password: @marker]}]
    )

    start_supervised!({BroadwayBuffer, name: :broadway_tool_test_buffer})
    Phantom.Test.start(router: Router)
    session = build_session(Router)

    send_messages(pipeline, [@marker, {:fail, @marker}, {:raise, @marker}, {:s3, @marker}])

    content =
      eventually(fn ->
        %{structuredContent: content} =
          call_tool(session, :runtime_broadway, %{pipeline: inspect(pipeline)})

        [row] = content.rows
        row.failed == 3 && content
      end)

    assert %{errors: [], truncated: false, rows: [%{messages: 4}]} = content
    refute inspect(content, limit: :infinity, printable_limit: :infinity) =~ @marker

    kept = :ets.tab2list(:broadway_tool_test_buffer)
    refute inspect(kept, limit: :infinity, printable_limit: :infinity) =~ @marker
  end
end
