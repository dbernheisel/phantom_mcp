defmodule Phantom.DashboardTest.Busy do
  # A named process, on this node or another, that leaves its messages waiting.
  def start(name, node, waiting) do
    {:ok, pid} = :erpc.call(node, Agent, :start, [Map, :new, [], [name: name]])
    pile_up(pid, waiting)
  end

  # Suspended, a process answers only system messages.
  def pile_up(pid, waiting) do
    :sys.suspend(pid)
    for _message <- 1..waiting//1, do: send(pid, :work)
    pid
  end

  # For Agent.update/4, which runs it in the process on any node.
  def label(state, label) do
    Process.set_label(label)
    state
  end

  # Also for Agent.update/4: a heap of that many words at least.
  def grow_heap(state, words) do
    Process.flag(:min_heap_size, words)
    :erlang.garbage_collect()
    state
  end

  # A process on the same node that monitors it, as one that waits for a reply does.
  def watch(pid, times \\ 1) do
    watcher = Node.spawn(node(pid), __MODULE__, :monitor, [pid, times, self()])

    receive do
      {^watcher, :monitoring} -> watcher
    end
  end

  def monitor(pid, times, test) do
    for _time <- 1..times, do: Process.monitor(pid)
    send(test, {self(), :monitoring})
    Process.sleep(:infinity)
  end

  # A named process with messages waiting that a process on another node calls,
  # and never answers.
  def called_from(node, name, waiting) do
    test = self()

    pid =
      spawn_link(fn ->
        Process.register(self(), name)
        send(test, {self(), :registered})

        receive do
          {:"$gen_call", _from, :never} -> send(test, {self(), :called})
        end

        Process.sleep(:infinity)
      end)

    receive do: ({^pid, :registered} -> :ok)
    for _message <- 1..waiting//1, do: send(pid, :work)
    Node.spawn(node, :gen_server, :call, [pid, :never, :infinity])
    receive do: ({^pid, :called} -> pid)
  end

  # Until it's gone, the next test's pages list it too.
  def kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end
end
