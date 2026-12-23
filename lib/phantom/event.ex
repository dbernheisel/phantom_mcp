defmodule Phantom.Event do
  @moduledoc """
  An event type a client can subscribe to with the MCP Events extension
  (`io.modelcontextprotocol/events`), and the functions to publish its
  events.

  > #### Experimental {: .warning}
  >
  > The Events extension is in Beta, so this API may change.

  Declare event types in your router with `Phantom.Router.event/2`. Each one
  says how its events are found:

  - **With a handler**, Phantom calls `handler(arguments, cursor, session)` to
    read events after `cursor` from your upstream, such as a database table or
    an API with history. Return `{:ok, batch(events, cursor: next)}`. A `nil`
    cursor means "start from now": return no events and the current position.
  - **Emit-only** (`emit_only: true`), your code calls `emit/3` as events
    happen. Every node keeps the recent ones in a bounded buffer, so a client
    can poll or stream from any node. Events emitted while a node restarts are
    lost, as the spec allows for emit-only types.

  Clients receive events by polling (`events/poll`), on a long-lived stream
  (`events/stream`), or by webhook (`events/subscribe`). An event type lists
  the delivery modes it offers with `:delivery`.

  See the [Events](events.md) guide.
  """

  alias Phantom.Event.Buffer
  alias Phantom.Request
  alias Phantom.Tool.JSONSchema

  @extension "io.modelcontextprotocol/events"
  @deliveries [:poll, :push, :webhook]
  @default_max_events 100

  defstruct [
    :name,
    :description,
    :handler,
    :function,
    :input_schema,
    :payload_schema,
    :match,
    :meta,
    delivery: [:poll, :push],
    emit_only: false,
    poll_interval: to_timeout(second: 30),
    location: %{}
  ]

  @type delivery :: :poll | :push | :webhook

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t() | nil,
          handler: module(),
          function: atom() | nil,
          input_schema: JSONSchema.t() | nil,
          payload_schema: map() | nil,
          match: atom() | nil,
          meta: map() | nil,
          delivery: [delivery()],
          emit_only: boolean(),
          poll_interval: pos_integer(),
          location: map()
        }

  @type occurrence :: %{
          required(:event_id) => String.t(),
          required(:timestamp) => DateTime.t(),
          required(:data) => map(),
          optional(:cursor) => String.t() | nil
        }

  @type batch :: %{
          events: [occurrence()],
          cursor: String.t() | nil,
          has_more: boolean(),
          truncated: boolean()
        }

  @doc "The extension identifier, `#{@extension}`."
  def extension, do: @extension

  @doc false
  def build(attrs) do
    attrs = Map.new(attrs)
    name = attrs |> Map.fetch!(:name) |> to_string()
    validate_name!(name)
    emit_only = Map.get(attrs, :emit_only, false)

    attrs =
      attrs
      |> Map.put(:name, name)
      |> Map.put(:delivery, build_delivery!(Map.get(attrs, :delivery, [:poll, :push])))
      |> Map.put(:input_schema, JSONSchema.build(attrs[:input_schema]))
      |> Map.put_new_lazy(:function, fn -> if not emit_only, do: function_name(name) end)

    struct!(__MODULE__, attrs)
  end

  @doc false
  def function_name(name) do
    name |> to_string() |> String.replace(~r/[^A-Za-z0-9_]/, "_") |> String.to_atom()
  end

  defp build_delivery!(modes) when is_list(modes) and modes != [] do
    Enum.map(modes, fn mode ->
      mode = if is_binary(mode), do: String.to_existing_atom(mode), else: mode

      if mode in @deliveries,
        do: mode,
        else: raise(ArgumentError, "event delivery must be in #{inspect(@deliveries)}")
    end)
  end

  defp build_delivery!(modes) do
    raise ArgumentError,
          "event delivery must be a non-empty list of #{inspect(@deliveries)}, got: #{inspect(modes)}"
  end

  defp validate_name!(name) do
    if not (name =~ ~r/^[A-Za-z0-9_\-.\/]{1,128}$/) do
      raise ArgumentError,
            "event name must be 1 to 128 letters, digits, underscores, dashes, dots, or slashes, got: #{inspect(name)}"
    end
  end

  @doc "Represent an event type as JSON for `events/list`."
  def to_json(%__MODULE__{} = event) do
    Phantom.Utils.remove_nils(%{
      name: event.name,
      description: event.description,
      delivery: Enum.map(event.delivery, &Atom.to_string/1),
      inputSchema: JSONSchema.to_json(event.input_schema),
      payloadSchema: event.payload_schema || %{type: "object"},
      _meta: event.meta
    })
  end

  @doc """
  Build an event occurrence from a map or keyword list:

  - `:data` - required. The payload, matching the type's `payload_schema`.
  - `:event_id` - the upstream event's stable ID, such as a Stripe `evt_*`,
    so clients can drop duplicates. Defaults to a new UUIDv7.
  - `:timestamp` - a `DateTime` or ISO 8601 string. Defaults to now.
  - `:cursor` - with a handler, the position after this event. It lets
    Phantom split a batch for `maxEvents` and lets webhooks advance a
    client's cursor event by event.
  """
  def occurrence(attrs) do
    attrs = Map.new(attrs)

    %{
      event_id: to_string(Map.get_lazy(attrs, :event_id, &UUIDv7.generate/0)),
      timestamp: timestamp(Map.get(attrs, :timestamp)),
      data: Map.fetch!(attrs, :data),
      cursor: Map.get(attrs, :cursor)
    }
  end

  defp timestamp(nil), do: DateTime.utc_now()
  defp timestamp(%DateTime{} = timestamp), do: timestamp

  defp timestamp(timestamp) when is_binary(timestamp) do
    {:ok, timestamp, _offset} = DateTime.from_iso8601(timestamp)
    timestamp
  end

  @doc """
  Build the batch a handler returns: the events after the cursor it was given,
  and the position after them.

  - `:cursor` - the position after the last event, or after what the handler
    checked when it found none. `nil` when the type can't replay.
  - `:has_more` - more events are ready beyond this batch.
  - `:truncated` - the handler started later than the cursor it was given,
    such as one past the upstream's retention, so events may be missing.
  """
  def batch(events, opts \\ []) do
    %{
      events: Enum.map(events, &occurrence/1),
      cursor: Keyword.get(opts, :cursor),
      has_more: Keyword.get(opts, :has_more, false),
      truncated: Keyword.get(opts, :truncated, false)
    }
  end

  @doc """
  Publish an event of an emit-only type. Every node keeps it in its buffer and
  wakes the streams and webhook subscriptions of that type. Takes the same
  attributes as `occurrence/1`.

      Phantom.Event.emit(MyApp.MCP.Router, "incident.created",
        event_id: incident.id,
        data: %{id: incident.id, severity: incident.severity}
      )

  Raises `ArgumentError` when the router has no emit-only type with that name.
  """
  def emit(router, name, attrs) do
    name = to_string(name)

    case fetch_type(router, name) do
      {:ok, %__MODULE__{emit_only: true}} ->
        Buffer.publish(router, name, occurrence(attrs))

      {:ok, %__MODULE__{}} ->
        raise ArgumentError,
              "#{inspect(router)} event #{inspect(name)} has a handler; only emit_only types can emit"

      :error ->
        raise ArgumentError, "#{inspect(router)} has no event type #{inspect(name)}"
    end
  end

  @doc """
  End every push stream and webhook subscription to an event type, on every
  node. Each client is sent `error`, which defaults to `NotFound` for a
  removed type. For an incompatible schema change, pass
  `Phantom.Request.unsupported(%{feature: "inputSchema", reason: "schema_changed"})`.

  Revoked access needs no call: Phantom checks
  `c:Phantom.Router.authorize_event_subscription/3` before each delivery.
  """
  def terminate(router, name, error \\ Request.entity_not_found(%{kind: "event"})) do
    Buffer.terminate(router, to_string(name), error)
  end

  @doc false
  def fetch_type(router, session \\ nil, name) do
    Phantom.Cache.register(router)

    case Enum.find(Phantom.Cache.list(session, router, :events), &(&1.name == name)) do
      nil -> :error
      event -> {:ok, event}
    end
  end

  @doc false
  # Read the events after `cursor` from the type's handler or buffer, applying
  # `maxEvents` and `maxAgeMs`. Returns `{:ok, batch}` or `{:error, error}`.
  def fetch(%__MODULE__{} = event, args, cursor, session, opts) do
    do_fetch(event, args, cursor, session, opts)
  catch
    kind, reason -> JSONSchema.reraise(kind, reason, __STACKTRACE__, event.input_schema)
  end

  defp do_fetch(%__MODULE__{emit_only: true} = event, args, cursor, session, opts) do
    match = fn occurrence -> matches?(event, args, occurrence, session) end

    {:ok,
     Buffer.fetch(session.router, event.name, cursor,
       match: match,
       max_events: Keyword.get(opts, :max_events) || @default_max_events,
       max_age_ms: if(cursor, do: Keyword.get(opts, :max_age_ms))
     )}
  end

  defp do_fetch(%__MODULE__{} = event, args, cursor, session, opts) do
    case apply(event.handler, event.function, [args, cursor, session]) do
      {:ok, %{events: events} = batch} when is_list(events) ->
        {:ok,
         batch
         |> limit_age(if(cursor, do: Keyword.get(opts, :max_age_ms)))
         |> limit_events(Keyword.get(opts, :max_events))}

      {:error, error} when is_map(error) ->
        {:error, error}

      other ->
        raise ArgumentError,
              "#{inspect(event.handler)}.#{event.function}/3 must return {:ok, Phantom.Event.batch(...)} or {:error, error}, got: #{inspect(other)}"
    end
  end

  defp matches?(%__MODULE__{match: nil}, _args, _occurrence, _session), do: true

  defp matches?(%__MODULE__{match: match, handler: handler}, args, occurrence, session),
    do: apply(handler, match, [args, occurrence, session]) == true

  defp limit_age(batch, nil), do: batch

  defp limit_age(batch, max_age_ms) do
    floor = DateTime.add(DateTime.utc_now(), -max_age_ms, :millisecond)
    {old, recent} = Enum.split_with(batch.events, &(DateTime.compare(&1.timestamp, floor) == :lt))
    %{batch | events: recent, truncated: batch.truncated or old != []}
  end

  # A batch can be split only where an event carries its own cursor.
  defp limit_events(batch, max) when is_integer(max) and length(batch.events) > max do
    {kept, _rest} = Enum.split(batch.events, max)

    case List.last(kept) do
      %{cursor: cursor} when is_binary(cursor) ->
        %{batch | events: kept, cursor: cursor, has_more: true}

      _ ->
        batch
    end
  end

  defp limit_events(batch, _max), do: batch

  @doc false
  def occurrence_json(name, occurrence, cursor \\ :omit) do
    json = %{
      eventId: occurrence.event_id,
      name: name,
      timestamp: DateTime.to_iso8601(occurrence.timestamp),
      data: occurrence.data
    }

    if cursor == :omit, do: json, else: Map.put(json, :cursor, cursor)
  end
end
