defmodule Phantom.Event.Webhook do
  @moduledoc """
  A webhook subscription to an event type, made with `events/subscribe`.
  **Experimental.**

  Phantom POSTs each matching event to the client's URL, signed with the
  client's secret under [Standard Webhooks](https://www.standardwebhooks.com),
  so any Standard Webhooks library verifies it. Every POST goes through
  `Phantom.Webhook`, which refuses private addresses and doesn't follow
  redirects, and needs the optional `:mint` dependency. Group keeps one
  delivery per subscription across the cluster and moves it to another node
  when its node stops.

  Webhook delivery needs an authenticated principal: set one with
  `Phantom.Session.put_principal/2` in `c:Phantom.Router.connect/2`. Callers
  without one aren't offered webhook delivery, and get `Forbidden` if they
  ask for it.

  Before the first delivery to a URL, Phantom POSTs a `verification`
  envelope with a challenge that the endpoint must echo, and remembers the
  answer for the principal and URL for a day.

  Each event is retried on its own when the endpoint fails, then given up.
  A subscription whose deliveries keep failing is suspended until the client
  refreshes it with `events/subscribe`; one that never expires is ended
  instead.

  ## Options

  Set these in the router's `:events` option:

    * `:webhook_store` - a `Phantom.Event.Webhook.Store`. Defaults to
      `Phantom.Event.Webhook.ETSStore`, which forgets subscriptions on
      restart.
    * `:webhook_default_ttl_ms` - the grant when the client suggests none.
      Defaults to an hour.
    * `:webhook_min_ttl_ms` and `:webhook_max_ttl_ms` - the bounds of a
      grant. Default to a minute and a day. A client may ask for no expiry
      with `ttlMs: null`, which Phantom grants only with a durable store.
    * `:webhook_retry_backoff` - the waits, in milliseconds, between
      attempts to deliver one event. Defaults to
      `[5_000, 30_000, 120_000, 600_000]`: five attempts over about 13
      minutes.
    * `:webhook_suspension` - when to suspend a subscription: `:window_ms`
      (an hour), `:min_attempts` (100), and `:failure_rate` (0.95). A
      subscription is suspended when more than `:failure_rate` of at least
      `:min_attempts` deliveries in the last `:window_ms` failed.
    * `:webhook_verifications_per_minute` - verification POSTs allowed to
      one host each minute. Defaults to 10.
    * `:allow_private_webhook_urls` - allow `http` URLs and private
      addresses, for development and tests. Defaults to `false`.
  """

  alias Phantom.Event
  alias Phantom.Event.Webhook.Delivery
  alias Phantom.Request
  alias Phantom.Session

  @verified Phantom.Event.Webhook.Verified
  @verified_for to_timeout(day: 1)
  @timeout to_timeout(second: 5)

  defstruct [
    :id,
    :router,
    :name,
    :url,
    :secret,
    :principal,
    :cursor,
    :refresh_before,
    arguments: %{},
    assigns: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          router: module(),
          name: String.t(),
          arguments: map(),
          url: String.t(),
          secret: String.t(),
          principal: String.t(),
          assigns: map(),
          cursor: String.t() | nil,
          refresh_before: DateTime.t() | nil
        }

  @doc """
  Start delivering the subscriptions a durable `Phantom.Event.Webhook.Store`
  kept for `router`. Call it once when your application starts. Expired
  subscriptions, and those to event types the router no longer has, are
  removed instead.
  """
  def restore(router) do
    store = store(router)
    now = DateTime.utc_now()

    for subscription <- store.list(router) do
      with true <-
             is_nil(subscription.refresh_before) or
               DateTime.after?(subscription.refresh_before, now),
           {:ok, _event} <- Event.fetch_type(router, subscription.name),
           {:ok, _pid} <- Delivery.start(router, subscription.id) do
        :ok
      else
        :ignore -> :ok
        _ -> store.delete(router, subscription.id)
      end
    end

    :ok
  end

  @doc false
  def subscribe(%Event{} = event, args, params, opts, %Session{} = session) do
    router = session.router

    with :ok <- require_principal(session),
         {:ok, url, secret} <- delivery(router, params["delivery"]),
         {:ok, ttl} <- grant_ttl(router, params) do
      id = derive_id(router, session.principal, url, event.name, args)

      case Delivery.whereis(id) do
        nil ->
          subscription = %__MODULE__{
            id: id,
            router: router,
            name: event.name,
            arguments: args,
            url: url,
            secret: secret,
            principal: session.principal,
            assigns: session.assigns,
            refresh_before: refresh_before(ttl)
          }

          start(subscription, event, params["cursor"], opts, session)

        pid ->
          Delivery.refresh(pid, secret, refresh_before(ttl))
      end
    end
  end

  defp start(subscription, event, cursor, opts, session) do
    with :ok <- verify(subscription),
         {:ok, batch} <- Event.fetch(event, subscription.arguments, cursor, session, opts) do
      # The watermark: nothing at or before it is still to be delivered. The
      # delivery reads from there, starting with this batch's events.
      watermark = if batch.events == [], do: batch.cursor, else: cursor
      subscription = %{subscription | cursor: watermark}
      store(subscription.router).put(subscription.router, subscription)

      case Delivery.start(subscription.router, subscription.id) do
        {:ok, _pid} ->
          {:ok,
           %{
             id: subscription.id,
             refreshBefore: iso8601(subscription.refresh_before),
             cursor: watermark,
             truncated: batch.truncated
           }}

        # Another subscribe started it first.
        :ignore ->
          Delivery.refresh(
            Delivery.whereis(subscription.id),
            subscription.secret,
            subscription.refresh_before
          )
      end
    end
  end

  @doc false
  def unsubscribe(%Event{} = event, args, params, %Session{} = session) do
    router = session.router

    with :ok <- require_principal(session),
         {:ok, url} <- fetch_url(params["delivery"]) do
      id = derive_id(router, session.principal, url, event.name, args)

      case Delivery.whereis(id) do
        nil -> store(router).delete(router, id)
        pid -> Delivery.unsubscribe(pid)
      end
    end
  end

  defp require_principal(%Session{principal: principal}) when is_binary(principal), do: :ok

  defp require_principal(_session),
    do: {:error, Request.forbidden("Webhook delivery requires an authenticated principal")}

  defp delivery(router, %{"url" => url, "secret" => secret}) when is_binary(secret) do
    with {:ok, url} <- fetch_url(%{"url" => url}),
         :ok <- validate_url(router, url),
         :ok <- validate_secret(secret) do
      {:ok, url, secret}
    end
  end

  defp delivery(_router, _delivery),
    do: {:error, Request.invalid_params(%{delivery: "must have a url and a secret"})}

  defp fetch_url(%{"url" => url}) when is_binary(url), do: {:ok, url}
  defp fetch_url(_delivery), do: {:error, Request.invalid_params(%{delivery: "must have a url"})}

  defp validate_url(router, url) do
    case Phantom.Webhook.validate_url(url, allow_private_networks: allow_private?(router)) do
      :ok -> :ok
      {:error, reason} -> {:error, Request.invalid_params(%{delivery: %{url: reason}})}
    end
  end

  # A Standard Webhooks secret: `whsec_` and the base64 of 24 to 64 bytes.
  defp validate_secret("whsec_" <> encoded) do
    case Base.decode64(encoded) do
      {:ok, key} when byte_size(key) in 24..64 -> :ok
      _ -> invalid_secret()
    end
  end

  defp validate_secret(_secret), do: invalid_secret()

  defp invalid_secret do
    {:error,
     Request.invalid_params(%{
       delivery: %{secret: "must be whsec_ followed by the base64 of 24 to 64 random bytes"}
     })}
  end

  # The client suggests a TTL and the server grants one within its bounds. No
  # expiry is granted only when asked for, and only with a durable store.
  defp grant_ttl(router, params) do
    lower = option(router, :webhook_min_ttl_ms, to_timeout(minute: 1))
    upper = option(router, :webhook_max_ttl_ms, to_timeout(day: 1))

    case Map.fetch(params, "ttlMs") do
      :error ->
        {:ok, option(router, :webhook_default_ttl_ms, to_timeout(hour: 1))}

      {:ok, nil} ->
        {:ok, if(store(router).durable?(), do: :infinity, else: upper)}

      {:ok, ttl} when is_integer(ttl) and ttl > 0 ->
        {:ok, ttl |> min(upper) |> max(lower)}

      {:ok, _ttl} ->
        {:error, Request.invalid_params(%{ttlMs: "must be a positive integer or null"})}
    end
  end

  defp refresh_before(:infinity), do: nil

  defp refresh_before(ttl),
    do: DateTime.utc_now() |> DateTime.add(ttl, :millisecond) |> DateTime.truncate(:millisecond)

  @doc false
  def iso8601(nil), do: nil
  def iso8601(datetime), do: DateTime.to_iso8601(datetime)

  # The id is a routing handle, stable for the subscription key across
  # refreshes, nodes, and restarts. Arguments are compared as canonical JSON.
  @doc false
  def derive_id(router, principal, url, name, args) do
    key = canonical_json([inspect(router), principal, url, name, args])
    "sub_" <> (:crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 16))
  end

  defp canonical_json(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> [JSON.encode!(key), ?:, canonical_json(value)] end)

    [?{, Enum.intersperse(pairs, ?,), ?}]
  end

  defp canonical_json(list) when is_list(list),
    do: [?[, list |> Enum.map(&canonical_json/1) |> Enum.intersperse(?,), ?]]

  defp canonical_json(value), do: JSON.encode!(value)

  ## Endpoint verification

  # The endpoint proves it wants deliveries by echoing a challenge. A success
  # covers the principal's subscriptions to that URL.
  defp verify(subscription) do
    %{router: router, principal: principal, url: url} = subscription
    key = {router, principal, url}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@verified, key) do
      [{^key, until}] when until > now ->
        :ok

      _ ->
        with :ok <- limit_verifications(router, URI.parse(url).host),
             :ok <- challenge(subscription) do
          :ets.insert(@verified, {key, now + @verified_for})
          :ok
        end
    end
  end

  defp challenge(subscription) do
    challenge = random_id()
    body = JSON.encode!(%{type: "verification", challenge: challenge})

    case post(subscription, [subscription.secret], message_id("verification"), body,
           max_body_bytes: 4096
         ) do
      {:ok, %{body: answer}} ->
        if echoed?(answer, challenge),
          do: :ok,
          else: {:error, Request.callback_endpoint_error(:challenge_failed)}

      error ->
        {:error, Request.callback_endpoint_error(category(error))}
    end
  end

  defp echoed?(answer, challenge) when is_binary(answer) do
    case JSON.decode(answer) do
      {:ok, %{"challenge" => echo}} when is_binary(echo) ->
        Plug.Crypto.secure_compare(echo, challenge)

      _ ->
        false
    end
  end

  defp echoed?(_answer, _challenge), do: false

  # A soft limit per host and minute, so subscribing a URL can't make this
  # server flood its host with challenges.
  defp limit_verifications(router, host) do
    limit = option(router, :webhook_verifications_per_minute, 10)
    minute = div(System.system_time(:second), 60)
    key = {:host, router, host}

    count =
      case :ets.lookup(@verified, key) do
        [{^key, ^minute, _count}] -> :ets.update_counter(@verified, key, {3, 1})
        _ -> :ets.insert(@verified, {key, minute, 1}) && 1
      end

    if count <= limit,
      do: :ok,
      else:
        {:error, Request.resource_exhausted(%{reason: "Too many verifications for this host"})}
  end

  ## Signing and posting

  @doc false
  # POST a signed body. `secrets` holds the current secret first, then any
  # previous one still in its grace period: Standard Webhooks receivers accept
  # a delivery when any of the signatures verifies.
  def post(subscription, secrets, message_id, body, opts \\ []) do
    headers = [
      {"x-mcp-subscription-id", subscription.id}
      | signature_headers(secrets, message_id, body)
    ]

    Phantom.Webhook.post(
      subscription.url,
      body,
      [
        headers: headers,
        timeout: @timeout,
        allow_private_networks: allow_private?(subscription.router)
      ] ++ opts
    )
  end

  @doc false
  def signature_headers(secrets, message_id, body) do
    timestamp = Integer.to_string(System.system_time(:second))

    signatures =
      Enum.map_join(secrets, " ", fn "whsec_" <> encoded ->
        mac =
          :crypto.mac(:hmac, :sha256, Base.decode64!(encoded), [
            message_id,
            ?.,
            timestamp,
            ?.,
            body
          ])

        "v1," <> Base.encode64(mac)
      end)

    [
      {"webhook-id", message_id},
      {"webhook-timestamp", timestamp},
      {"webhook-signature", signatures}
    ]
  end

  @doc false
  # A `webhook-id`: high entropy, and only letters, digits, `_` and `-`.
  def message_id(nil), do: "msg_" <> random_id()
  def message_id(type), do: "msg_#{type}_" <> random_id()

  defp random_id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @doc false
  def category(result), do: Phantom.Webhook.error_category(result) || :connection_refused

  @doc false
  def store(router), do: option(router, :webhook_store, Phantom.Event.Webhook.ETSStore)

  @doc false
  def option(router, key, default),
    do: Keyword.get(router.__phantom__(:info).event_options, key, default)

  defp allow_private?(router), do: option(router, :allow_private_webhook_urls, false)
end

defimpl Inspect, for: Phantom.Event.Webhook do
  def inspect(webhook, opts) do
    params = %{"name" => webhook.name, "arguments" => webhook.arguments}

    %{"arguments" => args} =
      Phantom.Request.redact_params("events/subscribe", params, webhook.router)

    Inspect.Any.inspect(%{webhook | arguments: args}, opts)
  end
end
