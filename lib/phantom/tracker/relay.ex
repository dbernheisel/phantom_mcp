defmodule Phantom.Tracker.Relay do
  @moduledoc false
  # `Group.dispatch/4` reaches only the members this node has learned of, so
  # a message sent just after another node's join is lost. A join is visible
  # on its own node at once, so `Phantom.Tracker` sends its messages to this
  # process on every node, which delivers them to the local members, in the
  # order each sender sent them. A member receives them at the `pid` of its
  # entry (see `Phantom.Tracker`).

  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def dispatch(group, message) do
    for node <- Node.list(),
        do: :erlang.send({__MODULE__, node}, {group, message}, [:noconnect])

    dispatch_local(group, message)
  end

  @impl GenServer
  def init(nil), do: {:ok, nil}

  @impl GenServer
  def handle_info({group, message}, state) do
    dispatch_local(group, message)
    {:noreply, state}
  end

  defp dispatch_local(group, message) do
    for {_member, %{meta: %{pid: pid}}} <- Group.local_members(Phantom.Group, group),
        do: send(pid, message)

    :ok
  end
end
