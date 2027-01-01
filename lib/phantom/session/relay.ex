defmodule Phantom.Session.Relay do
  @moduledoc false
  # The address of one request, as `session.pid`, when the process that
  # serves it goes on to serve others: a web server's connection process
  # serves every request of an HTTP/1.1 connection, and a proxy can reuse that
  # connection for another client. The relay passes what it receives to that
  # process, its owner, and exits when the owner stops it or exits. What is
  # sent to the request later goes to a process that no longer exists,
  # instead of to the owner's next request.
  #
  # The owner receives `{Phantom.Session.Relay, relay, message}`, in the order
  # the relay received the messages. A `GenServer.call/3` is answered by the
  # owner, and its caller exits when the relay does.

  @doc "Starts a relay to the calling process."
  def start do
    owner = self()
    spawn(fn -> relay(owner, Process.monitor(owner)) end)
  end

  @doc """
  Waits until the calling process has every message that its relay was sent before
  this, for it to receive.
  """
  def flush(relay) do
    monitor = Process.monitor(relay)
    send(relay, {:flushed, monitor})

    receive do
      {__MODULE__, ^relay, {:flushed, ^monitor}} -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, :process, ^relay, _reason} -> true
    end
  end

  @doc """
  Stops the calling process's relay, and drops what the relay has passed on
  that is yet to be received.
  """
  def stop(relay) do
    monitor = Process.monitor(relay)
    Process.exit(relay, :kill)

    # Nothing from the relay arrives after this.
    receive do
      {:DOWN, ^monitor, :process, ^relay, _reason} -> drop_relayed(relay)
    end
  end

  defp relay(owner, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :ok

      message ->
        send(owner, {__MODULE__, self(), message})
        relay(owner, monitor)
    end
  end

  defp drop_relayed(relay) do
    receive do
      {__MODULE__, ^relay, _message} -> drop_relayed(relay)
    after
      0 -> :ok
    end
  end
end
