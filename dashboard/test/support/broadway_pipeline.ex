defmodule Phantom.DashboardTest.BroadwayPipeline do
  # A pipeline with two batchers. A `{:fail, _}` message fails in the processor, one that's
  # `{:s3, _}` goes to the s3 batcher, whose batches fail, and any other to the default one.
  use Broadway

  alias Broadway.Message

  def child_spec(opts),
    do: %{id: opts[:name], start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  def start_link(opts) do
    [
      producer: [module: {Broadway.DummyProducer, []}],
      processors: [default: [concurrency: 2, max_demand: 4]],
      batchers: [
        default: [concurrency: 3, batch_size: 5, batch_timeout: 10],
        s3: [batch_size: 2, batch_timeout: 20]
      ]
    ]
    |> Keyword.merge(opts)
    |> then(&Broadway.start_link(__MODULE__, &1))
  end

  # Runs one on another node, until that stops.
  def start_on(node, opts) do
    pid = Node.spawn(node, __MODULE__, :run, [opts, self()])
    monitor = Process.monitor(pid)

    receive do
      {^pid, :ready} -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, _, _, reason} -> raise "Broadway didn't start: #{inspect(reason)}"
    end
  end

  def run(opts, test) do
    {:ok, _} = Application.ensure_all_started([:elixir, :logger, :broadway])
    {:ok, _} = start_link(opts)
    send(test, {self(), :ready})
    Process.sleep(:infinity)
  end

  @impl true
  def handle_message(_processor, %Message{data: {:fail, _}} = message, _context),
    do: Message.failed(message, "failed: #{inspect(message.data)}")

  def handle_message(_processor, %Message{data: {:s3, _}} = message, _context),
    do: Message.put_batcher(message, :s3)

  def handle_message(_processor, message, _context), do: message

  @impl true
  def handle_batch(:s3, messages, _batch_info, _context),
    do: Enum.map(messages, &Message.failed(&1, "failed: #{inspect(&1.data)}"))

  def handle_batch(_batcher, messages, _batch_info, _context), do: messages
end
