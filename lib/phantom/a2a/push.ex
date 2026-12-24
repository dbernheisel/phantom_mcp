defmodule Phantom.A2A.Push do
  @moduledoc """
  Delivers A2A push notifications: each event about a task is `POST`ed as
  JSON to the task's webhooks.

  A webhook URL comes from a client, so Phantom checks it when a config is
  created and again before each delivery: it must use `https`, and every
  address its host resolves to must be public, so a client can't make the
  agent call into its own network. Delivery connects to the address that was
  checked, doesn't follow redirects (see `Phantom.Webhook`), and sends:

    * `Authorization` - the config's `authentication`, such as `Bearer secret`
    * `X-A2A-Notification-Token` - the config's `token`

  Set `a2a: [allow_private_push_urls: true]` on the router to allow `http` and
  private addresses, such as in development.

  Each webhook gets a task's events in order, one at a time. A delivery that
  fails on the network or with a 408, 429, or 5xx answer is retried after 1, 5,
  and 30 seconds. Set `a2a: [push_retry_backoff: [...]]` on the router to change
  the delays, in milliseconds. Up to 100 events wait for each webhook, and later
  events are dropped. Events that wait are lost when the node stops. For durable
  delivery, override `c:Phantom.A2A.Agent.deliver_push/3`.

  Phantom doesn't read the body of a 200 answer.

  ## Telemetry

  Each attempt to deliver an event is a `[:phantom, :a2a, :push]` span, with this
  metadata:

    * `:config_id`, `:task_id`, `:url` and `:event`
    * `:attempt` - 1 for the first, 2 for its first retry
    * `:retries_left` - how many times the event is still retried if this attempt
      fails. On `:stop` it's 0 after a 2xx answer, or a failure that Phantom doesn't
      retry.
    * `:result` - only on `:stop`: `:ok` or `{:error, reason}`

  `:attempt` and `:retries_left` are `nil` when your application calls `deliver/3`
  without them.

  An event that is dropped without an attempt emits `[:phantom, :a2a, :push, :dropped]`,
  with the measurement `:system_time` and the metadata `:config_id`, `:task_id`, `:url`,
  `:event` and `:reason`: `:queue_full` when 100 events wait for the webhook, or
  `:not_started` when Phantom delivers to too many webhooks at once.
  """

  alias Phantom.A2A.{PushConfig, TaskRef}

  @retry_backoff [:timer.seconds(1), :timer.seconds(5), :timer.seconds(30)]

  @doc """
  Check a webhook URL with `Phantom.Webhook.validate_url/2`.

  ## Options

    * `:allow_private_networks` - allow `http` and private addresses
  """
  defdelegate validate_url(url, opts \\ []), to: Phantom.Webhook

  @doc """
  Deliver an event to a webhook and wait for the answer. Returns `:ok` for a
  2xx answer.

  ## Options

    * `:allow_private_networks` - as in `validate_url/2`
    * `:attempt` and `:retries_left` - for telemetry, when your application retries
  """
  def deliver(%PushConfig{} = config, event, opts \\ []) do
    meta =
      Map.merge(meta(config, event), %{
        attempt: opts[:attempt],
        retries_left: opts[:retries_left]
      })

    :telemetry.span([:phantom, :a2a, :push], meta, fn ->
      result = post(config, event, opts)
      retries_left = retries_left(result, meta.retries_left, opts[:retryable?])
      {result, %{}, Map.merge(meta, %{result: result, retries_left: retries_left})}
    end)
  end

  @doc false
  def dropped(config, event, reason) do
    :telemetry.execute(
      [:phantom, :a2a, :push, :dropped],
      %{system_time: System.system_time()},
      Map.put(meta(config, event), :reason, reason)
    )
  end

  defp meta(config, event),
    do: %{config_id: config.id, task_id: config.task_id, url: config.url, event: event}

  defp retries_left(_result, nil, _retryable?), do: nil
  defp retries_left(:ok, _left, _retryable?), do: 0

  # An application that retries by itself decides which failures it retries.
  defp retries_left({:error, _reason}, left, nil), do: left

  defp retries_left({:error, reason}, left, retryable?),
    do: if(retryable?.(reason), do: left, else: 0)

  defp post(config, event, opts) do
    body = JSON.encode!(Phantom.A2A.event_to_json(event))

    opts =
      opts
      |> Keyword.take([:allow_private_networks])
      |> Keyword.merge(content_type: "application/a2a+json", headers: headers(config))

    case Phantom.Webhook.post(config.url, body, opts) do
      {:ok, _answer} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # The default `c:Phantom.A2A.Agent.deliver_push/3`.
  def deliver_async(%PushConfig{} = config, event, %TaskRef{router: router} = ref) do
    a2a = router.__phantom__(:info).a2a
    opts = [allow_private_networks: a2a[:allow_private_push_urls] == true]
    backoff = Keyword.get(a2a, :push_retry_backoff, @retry_backoff)
    key = {router, ref.agent_id, config.task_id, config.id}

    Phantom.A2A.Push.Delivery.push(key, {config, event}, opts, backoff)
    :ok
  end

  defp headers(config) do
    []
    |> add_header("authorization", authorization(config.authentication))
    |> add_header("x-a2a-notification-token", config.token)
  end

  defp authorization(%{scheme: scheme, credentials: credentials}) when is_binary(credentials),
    do: "#{scheme} #{credentials}"

  defp authorization(_authentication), do: nil

  defp add_header(headers, _name, nil), do: headers
  defp add_header(headers, name, value), do: [{name, value} | headers]
end
