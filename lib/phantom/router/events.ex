defmodule Phantom.Router.Events do
  @moduledoc false
  # The `events/*` methods of the Events extension, which exists only under
  # MCP 2026-07-28.

  alias Phantom.Cache
  alias Phantom.Event
  alias Phantom.Request
  alias Phantom.Session
  alias Phantom.Tool.JSONSchema

  @default_heartbeat to_timeout(second: 30)
  @min_heartbeat to_timeout(second: 5)
  @max_heartbeat to_timeout(minute: 1)

  def dispatch(router, method, params, request, session) do
    if Session.stateless?(session),
      do: do_dispatch(router, method, params || %{}, request, session),
      else: {:error, Request.not_found(), session}
  end

  defp do_dispatch(router, "events/list", params, _request, session) do
    webhook? = not is_nil(session.principal)

    result =
      session
      |> Cache.list(router, :events)
      |> Enum.map(&without_webhook(&1, webhook?))
      |> Enum.reject(&(&1.delivery == []))
      |> Phantom.Router.paginate(params["cursor"], &Event.to_json/1)

    case result do
      {:ok, page, next_cursor} ->
        {:reply, Map.merge(%{events: page}, next_cursor || %{}), session}

      {:error, error} ->
        {:error, error, session}
    end
  end

  defp do_dispatch(router, "events/poll", params, _request, session) do
    with {:ok, event, args} <- subscription(router, :poll, params, session),
         {:ok, opts} <- fetch_options(params),
         {:ok, batch} <- Event.fetch(event, args, params["cursor"], session, opts) do
      {:reply,
       %{
         events: Enum.map(batch.events, &Event.occurrence_json(event.name, &1)),
         cursor: batch.cursor,
         truncated: batch.truncated,
         hasMore: batch.has_more,
         nextPollMs: event.poll_interval
       }, session}
    else
      {:error, error} -> {:error, error, session}
    end
  end

  defp do_dispatch(router, "events/stream", params, request, session) do
    with {:ok, event, args} <- subscription(router, :push, params, session),
         {:ok, opts} <- fetch_options(params),
         {:ok, heartbeat_ms} <- heartbeat(router, params),
         {:ok, batch} <- Event.fetch(event, args, params["cursor"], session, opts),
         {:ok, pid} <-
           Event.Stream.start(
             session: %{session | request: request},
             request_id: request.id,
             event: event,
             args: args,
             cursor: params["cursor"],
             batch: batch,
             heartbeat_ms: heartbeat_ms,
             finish: session.close_after_complete
           ) do
      send(session.pid, {:phantom_worker_started, request.id, pid})
      {:noreply, %{session | close_after_complete: false}}
    else
      {:error, error} when is_map(error) -> {:error, error, session}
    end
  end

  defp do_dispatch(router, "events/subscribe", params, request, session) do
    with {:ok, event, args} <- subscription(router, :webhook, params, session),
         {:ok, opts} <- fetch_options(params),
         {:ok, result} <-
           Event.Webhook.subscribe(event, args, params, opts, %{session | request: request}) do
      {:reply, result, session}
    else
      {:error, error} -> {:error, error, session}
    end
  end

  defp do_dispatch(router, "events/unsubscribe", params, _request, session) do
    with {:ok, event} <- fetch_type(router, params, session),
         {:ok, args} <- validate_arguments(event, params["arguments"]),
         :ok <- Event.Webhook.unsubscribe(event, args, params, session) do
      {:reply, %{}, session}
    else
      {:error, error} -> {:error, error, session}
    end
  end

  defp do_dispatch(_router, _method, _params, _request, session),
    do: {:error, Request.not_found(), session}

  # Webhook delivery needs an authenticated principal, so a caller without one
  # isn't offered it.
  defp without_webhook(event, true), do: event
  defp without_webhook(event, false), do: %{event | delivery: event.delivery -- [:webhook]}

  defp subscription(router, mode, params, session) do
    with {:ok, event} <- fetch_type(router, params, session),
         :ok <- supports(event, mode),
         {:ok, args} <- validate_arguments(event, params["arguments"]),
         :ok <- authorize(router, event, args, session) do
      {:ok, event, args}
    end
  end

  defp fetch_type(router, %{"name" => name}, session) when is_binary(name) do
    case Event.fetch_type(router, session, name) do
      {:ok, event} -> {:ok, event}
      :error -> {:error, Request.entity_not_found(%{kind: "event"})}
    end
  end

  defp fetch_type(_router, _params, _session),
    do: {:error, Request.invalid_params(%{name: "must be a string"})}

  defp supports(%Event{delivery: delivery}, mode) do
    if mode in delivery,
      do: :ok,
      else: {:error, Request.unsupported(%{feature: "deliveryMode", value: delivery_name(mode)})}
  end

  defp delivery_name(:push), do: "push"
  defp delivery_name(:poll), do: "poll"
  defp delivery_name(:webhook), do: "webhook"

  defp validate_arguments(event, nil), do: validate_arguments(event, %{})

  defp validate_arguments(event, args) when is_map(args) do
    case JSONSchema.maybe_validate(event.input_schema, args) do
      {:ok, validated} -> {:ok, validated}
      {:error, reasons} -> {:error, Request.invalid_params(%{validation_errors: reasons})}
    end
  end

  defp validate_arguments(_event, _args),
    do: {:error, Request.invalid_params(%{arguments: "must be an object"})}

  defp authorize(router, event, args, session) do
    case Phantom.Router.authorize_event_subscription(router, event, args, session) do
      :ok -> :ok
      {:forbidden, error} -> {:error, error}
    end
  end

  defp fetch_options(params) do
    with :ok <- optional_string(params, "cursor"),
         :ok <- optional_integer(params, "maxEvents", 1),
         :ok <- optional_integer(params, "maxAgeMs", 0) do
      {:ok, [max_events: params["maxEvents"], max_age_ms: params["maxAgeMs"]]}
    end
  end

  defp optional_string(params, key) do
    case params[key] do
      nil -> :ok
      value when is_binary(value) -> :ok
      _ -> {:error, Request.invalid_params(%{key => "must be a string or null"})}
    end
  end

  defp optional_integer(params, key, min) do
    case params[key] do
      nil -> :ok
      value when is_integer(value) and value >= min -> :ok
      _ -> {:error, Request.invalid_params(%{key => "must be an integer of at least #{min}"})}
    end
  end

  # The client suggests a heartbeat; the server's grant within its bounds is
  # authoritative.
  defp heartbeat(router, params) do
    options = router.__phantom__(:info).event_options
    default = Keyword.get(options, :heartbeat_ms, @default_heartbeat)
    lower = Keyword.get(options, :min_heartbeat_ms, @min_heartbeat)
    upper = Keyword.get(options, :max_heartbeat_ms, @max_heartbeat)

    with :ok <- optional_integer(params, "heartbeatMs", 1) do
      {:ok, (params["heartbeatMs"] || default) |> max(lower) |> min(upper)}
    end
  end
end
