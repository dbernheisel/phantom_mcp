defmodule Phantom.Dashboard.History.Recorder do
  @moduledoc false
  # Calls the store for `Phantom.Dashboard.History.Capture`, so that no store holds up a
  # call. It's one process, so that a question is recorded before how it ended.
  #
  # Capture is attached for as long as this process runs. Its events carry the process,
  # a count of the writes it has yet to make, which bounds its mailbox when a store is
  # slower than the calls, and since when it's attached.

  use GenServer

  require Logger

  alias Phantom.Dashboard.History.Capture

  @max_waiting 1_000

  @waiting 1
  @dropped 2

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Has `write` called later, or drops it when too many are waiting."
  def write({recorder, counts, _since}, event, write) do
    if :atomics.add_get(counts, @waiting, 1) <= @max_waiting do
      GenServer.cast(recorder, {:write, event, write})
    else
      :atomics.sub(counts, @waiting, 1)
      if :atomics.add_get(counts, @dropped, 1) == 1, do: log_dropping()
    end

    :ok
  end

  defp log_dropping do
    Logger.error(
      "Phantom.Dashboard.History isn't recording some calls, as its store is too slow: " <>
        "#{@max_waiting} are waiting for it"
    )
  end

  # What failed can hold sensitive values, so only its kind is logged.
  def log_failure(event, failure),
    do: Logger.error("Phantom.Dashboard.History couldn't record #{inspect(event)}: #{failure}")

  @impl GenServer
  def init(nil) do
    Process.flag(:trap_exit, true)
    counts = :atomics.new(2, signed: true)
    # One that was killed is still attached.
    Capture.detach()
    :ok = Capture.attach({self(), counts, System.system_time(:microsecond)})
    {:ok, counts}
  end

  @impl GenServer
  def handle_cast({:write, event, write}, counts) do
    call_store(event, write)
    if :atomics.sub_get(counts, @waiting, 1) == 0, do: :atomics.put(counts, @dropped, 0)
    {:noreply, counts}
  end

  # Such as a late reply to a store that stopped waiting for it.
  @impl GenServer
  def handle_info(_message, counts), do: {:noreply, counts}

  @impl GenServer
  def terminate(_reason, _counts), do: Capture.detach()

  defp call_store(event, write) do
    with {:error, reason} <- write.(), do: log_failure(event, inspect(reason))
  catch
    kind, reason -> log_failure(event, Capture.error_class(kind, reason, __STACKTRACE__))
  end
end
