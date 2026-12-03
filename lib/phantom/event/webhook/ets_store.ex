defmodule Phantom.Event.Webhook.ETSStore do
  @moduledoc """
  The default `Phantom.Event.Webhook.Store`. It keeps subscriptions in an ETS
  table on each node, so they don't survive a restart, and the server grants
  only subscriptions that expire.
  """

  @behaviour Phantom.Event.Webhook.Store

  use GenServer

  @table __MODULE__

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Phantom.Event.Webhook.Store
  def put(router, subscription) do
    :ets.insert(@table, {{router, subscription.id}, subscription})
    :ok
  end

  @impl Phantom.Event.Webhook.Store
  def delete(router, id) do
    :ets.delete(@table, {router, id})
    :ok
  end

  @impl Phantom.Event.Webhook.Store
  def fetch(router, id) do
    case :ets.lookup(@table, {router, id}) do
      [{_key, subscription}] -> {:ok, subscription}
      [] -> :error
    end
  end

  @impl Phantom.Event.Webhook.Store
  def list(router) do
    :ets.select(@table, [{{{router, :_}, :"$1"}, [], [:"$1"]}])
  end

  @impl Phantom.Event.Webhook.Store
  def durable?, do: false

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    # Endpoint verifications, kept per {principal, url}.
    :ets.new(Phantom.Event.Webhook.Verified, [:named_table, :public, :set])
    {:ok, nil}
  end
end
