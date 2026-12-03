defmodule Phantom.Event.Webhook.Handoff do
  @moduledoc false
  # Moves webhook deliveries to another node when theirs goes away.
  #
  # Every node's Handoff joins one Group process group and watches the
  # deliveries' registrations, whose metadata holds their subscriptions. When
  # the application stops, Handoff stops before the deliveries: it leaves the
  # group, then each local delivery finishes its in-flight POSTs, marks its
  # registration `handoff: true`, and exits. Peers may see that exit only as
  # Group's `:reconcile`, so the mark carries the intent. A node that
  # disappears without stopping leaves its deliveries behind as `:nodedown`
  # or `:peer_lease_expired`. Either way, every remaining
  # member hears that the registration ended, and the one that rendezvous
  # hashing picks for the subscription starts it. Group's registry keeps it
  # to one delivery if two nodes disagree.
  #
  # Any other exit, such as a crash, a supervisor's `:shutdown`, or an
  # unsubscribe, stays with the node it happened on.

  # Long enough for every delivery to finish its in-flight POSTs.
  use GenServer, shutdown: to_timeout(second: 10)

  alias Phantom.Event.Webhook
  alias Phantom.Event.Webhook.Delivery

  @compile {:no_warn_undefined, Group}

  @group Phantom.Group
  @members "phantom/webhook-handoff"
  @node_gone [:nodedown, :peer_lease_expired]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Process.flag(:trap_exit, true)
    :ok = Group.join(@group, @members)
    :ok = Group.monitor(@group, Delivery.prefix())
    {:ok, nil}
  end

  @impl GenServer
  def handle_info({:group, events, _info}, state) do
    for %{type: :unregistered, pid: pid, reason: reason, meta: meta} <- events,
        %{subscription: subscription} <- [meta],
        meta[:handoff] == true or reason in @node_gone,
        owner(subscription.id, node(pid)) == node() do
      take_over(subscription)
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, _state) do
    Group.leave(@group, @members)

    for {_, pid, _, [Delivery]} <- DynamicSupervisor.which_children(Phantom.Event.Supervisor),
        is_pid(pid) do
      Task.async(fn ->
        try do
          Delivery.hand_off(pid)
        catch
          # It ended before its turn: nothing to hand off.
          :exit, _reason -> :ok
        end
      end)
    end
    |> Task.await_many(:infinity)
  end

  # Every member computes the same owner for a subscription, among the nodes
  # in the group besides the one it left.
  defp owner(id, gone) do
    @group
    |> Group.members(@members)
    |> Enum.map(fn {pid, _meta} -> node(pid) end)
    |> Enum.uniq()
    |> List.delete(gone)
    |> Enum.max_by(&:erlang.phash2({id, &1}), fn -> nil end)
  end

  defp take_over(subscription) do
    Webhook.store(subscription.router).put(subscription.router, subscription)
    Delivery.start(subscription.router, subscription.id)
  end
end
