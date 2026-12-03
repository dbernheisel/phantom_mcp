defmodule Phantom.Event.Webhook.Store do
  @moduledoc """
  Where a router keeps its Events webhook subscriptions. **Experimental.**

  The default, `Phantom.Event.Webhook.ETSStore`, keeps them in memory on the
  node that delivers them. Another node takes them over when that node stops,
  but they end when every node restarts at once: clients subscribe again on
  their next refresh. A store that keeps subscriptions
  across restarts, such as `Phantom.Event.Webhook.DETSStore`, returns `true`
  from `c:durable?/0`, which lets the server
  grant subscriptions with no expiry. Configure one on the router:

      use Phantom.Router,
        name: "MyApp",
        events: [webhook_store: MyApp.WebhookStore]

  and restore its subscriptions when your application starts, after the
  router's `Phantom.Plug` or `Phantom.Tracker` is running:

      Phantom.Event.Webhook.restore(MyApp.MCP.Router)

  A subscription holds the client's signing secret, so store it encrypted.
  """

  @doc "Save a subscription, replacing any with the same `id`."
  @callback put(router :: module(), subscription :: Phantom.Event.Webhook.t()) :: :ok

  @doc "Remove the subscription with this `id`, if there is one."
  @callback delete(router :: module(), id :: String.t()) :: :ok

  @doc "The subscription with this `id`, read whenever its delivery starts."
  @callback fetch(router :: module(), id :: String.t()) ::
              {:ok, Phantom.Event.Webhook.t()} | :error

  @doc "All the router's subscriptions, for `Phantom.Event.Webhook.restore/1`."
  @callback list(router :: module()) :: [Phantom.Event.Webhook.t()]

  @doc "Whether subscriptions survive a restart."
  @callback durable?() :: boolean()
end
