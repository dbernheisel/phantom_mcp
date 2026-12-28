defmodule Phantom.Test.BroadwayPipeline do
  @moduledoc """
  A Broadway pipeline for the tests of `runtime_broadway`. What a message does is its data:

  - `{:fail, _}` is marked as failed, and `{:raise, _}` raises, in the processor.
  - `{:s3, _}` goes to the `s3` batcher, whose batches fail.
  - Anything else goes to the `default` batcher.
  """
  use Broadway

  alias Broadway.Message

  @doc "The options of a pipeline with two batchers, with `opts` over them."
  def options(name, opts \\ []) do
    Keyword.merge(
      [
        name: name,
        producer: [module: {Broadway.DummyProducer, []}],
        processors: [default: [concurrency: 2, max_demand: 4]],
        batchers: [
          default: [concurrency: 3, batch_size: 5, batch_timeout: 10],
          s3: [batch_size: 2, batch_timeout: 20]
        ]
      ],
      opts
    )
  end

  def child_spec(opts),
    do: %{id: opts[:name], start: {Broadway, :start_link, [__MODULE__, opts]}}

  @doc """
  Starts a pipeline on this node, held by a process of its own rather than the
  caller. Stop it with `stop_held/1`.
  """
  def start_held(opts) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        {:ok, _apps} = Application.ensure_all_started(:broadway)
        {:ok, _pipeline} = Broadway.start_link(__MODULE__, opts)
        send(parent, {:started, self()})
        receive do: (:stop -> :ok)
        Broadway.stop(opts[:name])
      end)

    receive do
      {:started, ^pid} ->
        Process.demonitor(monitor, [:flush])
        pid

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  @doc "Returns once the pipeline has stopped, so its name is free."
  def stop_held(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    receive do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> :ok)
  end

  @impl Broadway
  def process_name({:via, module, {registry, key}}, base_name),
    do: {:via, module, {registry, {key, base_name}}}

  def process_name(name, base_name), do: :"#{name}.Broadway.#{base_name}"

  @impl Broadway
  def handle_message(_processor, %Message{data: {:fail, _}} = message, _context),
    do: Message.failed(message, "failed: #{inspect(message.data)}")

  def handle_message(_processor, %Message{data: {:raise, _}} = message, _context),
    do: raise("raised: #{inspect(message.data)}")

  def handle_message(_processor, %Message{data: {:s3, _}} = message, _context),
    do: Message.put_batcher(message, :s3)

  def handle_message(_processor, message, _context), do: message

  @impl Broadway
  def handle_batch(:s3, messages, _batch_info, _context),
    do: Enum.map(messages, &Message.failed(&1, "failed: #{inspect(&1.data)}"))

  def handle_batch(_batcher, messages, _batch_info, _context), do: messages
end
