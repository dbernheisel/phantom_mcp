defmodule Phantom.Event.Webhook.DETSStore do
  @moduledoc """
  A `Phantom.Event.Webhook.Store` that keeps subscriptions in a DETS file, so
  they survive a restart, and the server can grant subscriptions that never
  expire. **Experimental.**

  Each node keeps the subscriptions it delivers in its own file. Start the
  store before the router's endpoint, and restore its subscriptions once the
  endpoint is running:

      children = [
        {Phantom.Event.Webhook.DETSStore, path: "/var/lib/my_app/webhooks.dets"},
        MyAppWeb.Endpoint,
        {Task, fn -> Phantom.Event.Webhook.restore(MyApp.MCP.Router) end}
      ]

  ```elixir
  use Phantom.Router,
    name: "MyApp",
    events: [webhook_store: Phantom.Event.Webhook.DETSStore]
  ```

  Every write is synced to disk.

  ## Who can read the file

  The file holds each client's signing secret, so keep it in a folder that only
  the application's user can enter. When the folder doesn't exist, the store
  creates it that way, with mode `0700`.

  The store never changes a folder that exists, and logs a warning when it starts
  if its mode gives other users access. It doesn't check access control lists.
  The file itself is set to `0600` once it's open, but in such a folder others may
  read it for a moment when it's created, and its temporary copies while it's
  repaired, which happens when a node was killed during a write.

  ## Options

    * `:path` - the file. Required.
  """

  @behaviour Phantom.Event.Webhook.Store

  use GenServer

  @table __MODULE__

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Phantom.Event.Webhook.Store
  def put(router, subscription) do
    :ok = :dets.insert(@table, {{router, subscription.id}, subscription})
    :dets.sync(@table)
  end

  @impl Phantom.Event.Webhook.Store
  def delete(router, id) do
    :ok = :dets.delete(@table, {router, id})
    :dets.sync(@table)
  end

  @impl Phantom.Event.Webhook.Store
  def fetch(router, id) do
    case :dets.lookup(@table, {router, id}) do
      [{_key, subscription}] -> {:ok, subscription}
      [] -> :error
    end
  end

  @impl Phantom.Event.Webhook.Store
  def list(router), do: :dets.select(@table, [{{{router, :_}, :"$1"}, [], [:"$1"]}])

  @impl Phantom.Event.Webhook.Store
  def durable?, do: true

  @impl GenServer
  def init(opts) do
    path = opts |> Keyword.fetch!(:path) |> create_folder!()
    Process.flag(:trap_exit, true)
    {:ok, @table} = :dets.open_file(@table, file: String.to_charlist(path), type: :set)
    File.chmod!(path, 0o600)
    {:ok, nil}
  end

  defp create_folder!(path) do
    case Phantom.Utils.create_private_folder(path) do
      {:ok, path} ->
        path

      {:error, reason} ->
        raise File.Error, reason: reason, action: "make directory", path: Path.dirname(path)
    end
  end

  @impl GenServer
  def terminate(_reason, _state), do: :dets.close(@table)
end
