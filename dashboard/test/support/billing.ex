defmodule Phantom.DashboardTest.Billing do
  # A GenServer to trace, whose state and messages have a secret.
  use GenServer

  def start(name), do: GenServer.start(__MODULE__, :secret, name: name)
  def start_link(name), do: GenServer.start_link(__MODULE__, :secret, name: name)
  def charge(server), do: GenServer.call(server, {:charge, :secret})

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:charge, _card}, _from, state), do: {:reply, :ok, state}
end
