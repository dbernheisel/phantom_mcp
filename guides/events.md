# Events

The [Events extension](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/3415-events-extension.md)
(`io.modelcontextprotocol/events`) lets clients subscribe to things that
happen on the server, such as a ticket changing or an incident opening.
Events require MCP `2026-07-28`; sessions on older protocols get
`Method not found`.

> #### Experimental {: .warning}
>
> The Events extension is in Beta, so this API may change.

Clients receive events in one of three ways, and each event type lists the
ones it offers:

| Mode | Method | How it works |
|---|---|---|
| Poll | `events/poll` | The client asks for events after its cursor, every `nextPollMs`. |
| Push | `events/stream` | One long-lived response carries events as notifications until the client closes it. |
| Webhook | `events/subscribe` | Phantom POSTs each event, signed, to a URL the client gave it. |

Phantom advertises the extension in `server/discover` when the router has
event types.

## When to use events

Use an event type when a client wants to hear about things that happen on
your server whether or not it asked anything, such as an incident opening, a
ticket changing queue, a payment arriving, or a build finishing. The client
subscribes to a type, narrowed by arguments, and gets every occurrence until
it stops.

| You want the client to | Use |
|---|---|
| Get an answer now | A [tool](tools.md) |
| Re-read a resource it already has when it changes | A [resource subscription](resources.md#subscriptions) |
| Follow one long call it made | [MCP Tasks](tasks.md) |
| Follow a job it delegated to your agent | An [A2A task](a2a.md#tasks), with streaming or push notifications |
| Hear about each new thing of a kind, from now on | An event type |

Then choose where events come from:

- **Emitted** by your code as things happen, with `Phantom.Event.emit/3`.
  Nothing to store, and every node shares them, but a client misses what
  happened before it subscribed or while every node restarted.
- **Read** by a handler from something with history, such as a table, an
  audit log, or an upstream API. A client can catch up from its cursor
  after any gap, so nothing is missed.

And let each client pick how it receives them:

- **Poll** suits agents that run on a schedule or between turns: they save
  the cursor and ask again.
- **Push** suits a client that stays connected, such as an IDE or chat app
  showing changes live.
- **Webhook** suits an agent that isn't running when the event happens: the
  POST wakes it. It needs an authenticated principal.

[Scenarios](#scenarios) shows each of these end to end, and
[Events and A2A](#events-and-a2a) shows how they fit with A2A agents.

## Declaring event types

An event type is either read from your upstream by a handler, or emitted by
your code as things happen.

### With a handler

A handler reads the events after a cursor from something with history, such
as a database table or an API. Phantom calls it as
`handler(arguments, cursor, session)`, named after the event by default:

```elixir
@description "A ticket changed status"
event "ticket.updated", payload_schema: %{type: "object"} do
  field :queue, :string, required: true
end

def ticket_updated(%{"queue" => queue}, nil, _session) do
  # A nil cursor means "from now": no events, and the current position.
  {:ok, Phantom.Event.batch([], cursor: MyApp.Tickets.head_cursor(queue))}
end

def ticket_updated(%{"queue" => queue}, cursor, _session) do
  {changes, next} = MyApp.Tickets.changes_after(queue, cursor)

  events =
    for change <- changes do
      [event_id: change.id, data: %{ticket: change.ticket_id}, cursor: change.cursor]
    end

  {:ok, Phantom.Event.batch(events, cursor: next)}
end
```

The cursor is yours: any string that tells you where to read from. Give each
event its own `:cursor` too, and Phantom can split a batch for a client's
`maxEvents`. Return `{:error, error}` when the upstream fails, such as
`{:error, Phantom.Request.internal_error("Tickets are unavailable")}`.

Push streams and webhooks call the handler every `:poll_interval` (30
seconds by default), which is also the `nextPollMs` Phantom tells polling
clients.

### Emit-only

An emit-only type has no handler. Your code publishes its events with
`Phantom.Event.emit/3`:

```elixir
event "incident.created", emit_only: true, match: :match_incident do
  field :severity, :string, in: ~w[P1 P2 P3]
end

def match_incident(%{"severity" => severity}, occurrence, _session),
  do: occurrence.data.severity == severity

def match_incident(_arguments, _occurrence, _session), do: true
```

```elixir
Phantom.Event.emit(MyApp.MCP.Router, "incident.created",
  event_id: incident.id,
  data: %{severity: incident.severity, title: incident.title}
)
```

`:match` decides which subscriptions receive an event. Without it, every
subscription to the type receives every event.

Every node keeps the most recent events of each type in a buffer, 1,000 by
default, and shares emitted events with the other nodes through Group. A
client can poll or stream from any node. A cursor older than the buffer, or
than the client's `maxAgeMs`, is answered
with `truncated: true` and the oldest events still kept. Events emitted
while a node restarts are lost, as the spec allows for emit-only types.

### Adding types at runtime

```elixir
Phantom.Cache.add_event(MyApp.MCP.Router,
  name: "build.finished",
  handler: MyApp.MCP.Builds,
  emit_only: true
)

Phantom.Cache.remove_event(MyApp.MCP.Router, "build.finished")
```

Clients listening with `subscriptions/listen` and `eventsListChanged: true`
receive `notifications/events/list_changed`. Removing a type ends its push
streams and webhook subscriptions with `NotFound`.

## Authorization

Phantom calls `c:Phantom.Router.authorize_event_subscription/3` when a
client subscribes or polls, and again before each delivery to a push stream
or webhook:

```elixir
def authorize_event_subscription("ticket.updated", %{"queue" => queue}, session) do
  if MyApp.Tickets.can_read?(session.principal, queue),
    do: :ok,
    else: {:error, "No access to this queue"}
end

def authorize_event_subscription(_name, _arguments, _session), do: :ok
```

A refusal is `Forbidden`. A stream or webhook whose access is revoked is
ended with `notifications/events/terminated`, or a `terminated` envelope.

To end every subscription to a type, such as after an incompatible change to
its schema, call `Phantom.Event.terminate/3`.

## Push streams

An `events/stream` request is answered with `notifications/events/active`,
then events as `notifications/events/event`, and a
`notifications/events/heartbeat` whenever the stream has been quiet for
`heartbeatMs`. The client suggests `heartbeatMs`, and Phantom keeps it within
the router's bounds. The stream ends when the client closes the response,
or on stdio when it sends `notifications/cancelled`.

## Webhooks

Webhook delivery needs an authenticated principal, your canonical ID for
who's calling. Set it in `c:Phantom.Router.connect/2`:

```elixir
def connect(session, %Plug.Conn{} = conn) do
  with {:ok, user} <- MyApp.Auth.verify_bearer(conn) do
    {:ok,
     session
     |> Phantom.Session.put_principal("user:#{user.id}")
     |> Phantom.Session.assign(user: user)}
  end
end
```

Callers without one aren't offered webhook delivery in `events/list`, and
get `Forbidden` from `events/subscribe`. A subscription is identified by the
principal, URL, event type, and arguments. Subscribing again with the same
four refreshes it, and changes its secret if the client sent a new one.

Webhooks work the same over stdio. There, Phantom calls `connect/2` once
with no request, so take the principal from where the server runs, such as
the local user:

```elixir
def connect(session, _stdio), do: {:ok, Phantom.Session.put_principal(session, "local")}
```

Each delivery is a POST signed under
[Standard Webhooks](https://www.standardwebhooks.com) with the client's
secret, so receivers verify it with any Standard Webhooks library. Phantom:

- refuses URLs that aren't `https`, or that resolve to a private address,
  and checks the address again before every POST;
- POSTs a `verification` challenge before the first delivery to a URL, and
  delivers only if the endpoint echoes it back;
- retries each event that fails, with backoff, then gives up on it. A `410`
  or `413` answer isn't retried;
- sends a cursor with each event that is safe for the client to persist,
  whatever order deliveries arrive in;
- suspends a subscription whose deliveries keep failing, until the client
  refreshes it;
- signs with both the old and new secret for a few minutes after the client
  changes it.

Subscriptions expire unless the client refreshes them. Phantom keeps the
lifetime a client asks for between a minute and a day, unless the router
says otherwise. Configure webhooks in the router's `:events` option:

```elixir
use Phantom.Router,
  name: "MyApp",
  events: [
    webhook_default_ttl_ms: to_timeout(minute: 30),
    webhook_retry_backoff: [to_timeout(second: 5), to_timeout(minute: 1), to_timeout(minute: 5)]
  ]
```

See `Phantom.Event.Webhook` for every option. Webhooks require the optional
`{:mint, "~> 1.10"}` dependency. In development,
`allow_private_webhook_urls: true` allows `http` and local URLs.

### Keeping subscriptions across restarts

Each subscription is delivered by one node in the cluster. When that node
stops, such as during a rolling deploy, it finishes the POSTs in flight and
another node carries on from the subscription's cursor. A node that
disappears without stopping has its subscriptions taken over the same way.
Events that weren't acknowledged are sent again.

By default, subscriptions are kept in memory, and when every node restarts at
once, clients subscribe again on their next refresh. To keep them, use
`Phantom.Event.Webhook.DETSStore`, which keeps each node's subscriptions in
a file, or implement `Phantom.Event.Webhook.Store`, such as with a database
table. Start the store, and restore its subscriptions once your endpoint is
running:

```elixir
children = [
  {Phantom.Event.Webhook.DETSStore, path: "/var/lib/my_app/webhooks.dets"},
  MyAppWeb.Endpoint,
  {Task, fn -> Phantom.Event.Webhook.restore(MyApp.MCP.Router) end}
]
```

```elixir
use Phantom.Router,
  name: "MyApp",
  events: [webhook_store: Phantom.Event.Webhook.DETSStore]
```

The file holds each client's signing secret, so keep it in a folder that only
your application's user can enter. The store creates a missing folder that way
(mode `0700`). It never changes a folder that exists, and logs a warning when it
starts if other users have access to it: they may read the file while it's
created or repaired.

A durable store can grant subscriptions that never expire, when a client asks
with `ttlMs: null`.

## Scenarios

### Announce a row after it's written

An incident tracker tells on-call agents when an incident opens. Emit after
the transaction commits, so a rollback never announces a row that doesn't
exist:

```elixir
@description "An incident was opened"
event "incident.created", emit_only: true, delivery: [:poll, :push, :webhook] do
  field :severity, :string, in: ~w[P1 P2 P3]
end
```

```elixir
def open_incident(attrs) do
  with {:ok, incident} <- %Incident{} |> Incident.changeset(attrs) |> Repo.insert() do
    Phantom.Event.emit(MyApp.MCP.Router, "incident.created",
      event_id: "incident-#{incident.id}",
      data: %{id: incident.id, severity: incident.severity, title: incident.title}
    )

    {:ok, incident}
  end
end
```

An emit-only type keeps only recent events in memory. When a client must not
miss any, read them from the table instead, as below.

### Read changes from a table

A ticketing app lets agents follow a queue, and an agent that was away
catches up from where it left off. Keep a change log with an increasing ID,
and use that ID as the cursor:

```elixir
@description "A ticket in the queue changed"
event "ticket.changed", delivery: [:poll, :push, :webhook] do
  field :queue, :string, required: true
end

def ticket_changed(%{"queue" => queue}, nil, _session),
  do: {:ok, Phantom.Event.batch([], cursor: to_string(MyApp.Tickets.last_change_id(queue)))}

def ticket_changed(%{"queue" => queue}, cursor, _session) do
  case Integer.parse(cursor) do
    {after_id, ""} ->
      changes = MyApp.Tickets.changes_after(queue, after_id, limit: 100)
      last_id = List.last(changes, %{id: after_id}).id

      events =
        for change <- changes do
          [
            event_id: "ticket-change-#{change.id}",
            data: %{ticket: change.ticket_id, status: change.status},
            cursor: to_string(change.id)
          ]
        end

      {:ok,
       Phantom.Event.batch(events, cursor: to_string(last_id), has_more: length(changes) == 100)}

    _invalid ->
      {:error, Phantom.Request.invalid_params(%{cursor: "is not a ticket change"})}
  end
end
```

```elixir
def changes_after(queue, after_id, limit: limit) do
  TicketChange
  |> where([c], c.queue == ^queue and c.id > ^after_id)
  |> order_by(:id)
  |> limit(^limit)
  |> Repo.all()
end
```

Push streams and webhooks call the handler every `:poll_interval`, so set it
to how fresh the events must be:

```elixir
event "ticket.changed", poll_interval: to_timeout(second: 10), delivery: [:poll, :push]
```

### Relay another service's webhooks

Your app already receives webhooks from a payment provider, and agents want
to know when a payment succeeds. Emit from the code that handles the
provider's webhook, after verifying it, with the provider's event ID:

```elixir
def handle_provider_event(%{"type" => "payment.succeeded", "id" => id} = event) do
  Phantom.Event.emit(MyApp.MCP.Router, "payment.succeeded",
    event_id: id,
    data: %{amount: event["data"]["amount"], customer: event["data"]["customer"]}
  )
end
```

Providers retry, so the same event can arrive twice. With the provider's ID
as `event_id`, clients drop the duplicate.

### Wake an agent with a webhook

An agent platform runs an agent only when there's work. It subscribes with
`events/subscribe` and a URL of its own, and each event POSTed there starts a
run. If that platform is a Phoenix app, its endpoint must:

- answer the `verification` challenge, which Phantom POSTs before the first
  event;
- verify every POST's signature with the secret it subscribed with;
- answer `2xx` quickly, and do the work later;
- pass `gap` and `terminated` envelopes on to the agent.

Verifying needs the raw body, so keep it in `Plug.Parsers`:

```elixir
plug Plug.Parsers,
  parsers: [:json],
  pass: ["application/json"],
  json_decoder: JSON,
  body_reader: {MyAppWeb.CacheBodyReader, :read_body, []}
```

```elixir
defmodule MyAppWeb.CacheBodyReader do
  def read_body(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, opts)
    conn = update_in(conn.assigns[:raw_body], &[body | &1 || []])
    {:ok, body, conn}
  end
end
```

```elixir
defmodule MyAppWeb.MCPEventController do
  use MyAppWeb, :controller

  def create(conn, params) do
    body = conn.assigns.raw_body |> Enum.reverse() |> IO.iodata_to_binary()
    [subscription_id] = get_req_header(conn, "x-mcp-subscription-id")

    with {:ok, secret} <- MyApp.Subscriptions.secret(subscription_id),
         :ok <- verify(conn, body, secret) do
      case params do
        %{"type" => "verification", "challenge" => challenge} ->
          json(conn, %{challenge: challenge})

        message ->
          [webhook_id] = get_req_header(conn, "webhook-id")
          MyApp.Agents.enqueue(subscription_id, webhook_id, message)
          send_resp(conn, 204, "")
      end
    else
      _invalid -> send_resp(conn, 401, "")
    end
  end

  # Standard Webhooks: HMAC-SHA256 of "id.timestamp.body", within 5 minutes.
  defp verify(conn, body, "whsec_" <> key) do
    with [id] <- get_req_header(conn, "webhook-id"),
         [timestamp] <- get_req_header(conn, "webhook-timestamp"),
         [signatures] <- get_req_header(conn, "webhook-signature"),
         {seconds, ""} <- Integer.parse(timestamp),
         true <- abs(System.os_time(:second) - seconds) <= 300 do
      mac = :crypto.mac(:hmac, :sha256, Base.decode64!(key), "#{id}.#{timestamp}.#{body}")
      expected = "v1," <> Base.encode64(mac)

      if Enum.any?(String.split(signatures, " "), &Plug.Crypto.secure_compare(&1, expected)),
        do: :ok,
        else: :error
    end
  end
end
```

`MyApp.Agents.enqueue/3` stores the message and starts the run, such as with
an Oban job unique on `webhook_id`: a retried delivery keeps its
`webhook-id`. Save the
`cursor` from each message: it's safe to resume from, whatever order the
POSTs arrive in.

## Events and A2A

Phantom serves [A2A agents](a2a.md) from the same router as your event
types. They answer different questions:

| | A2A task | Event type |
|---|---|---|
| Who starts it | A client that delegates a job to your agent | Your app, as things happen |
| Who hears about it | That client, and others `get_task/2` lets see the task | Every client subscribed to the type |
| What it carries | One job's status, messages, and artifacts | One occurrence |
| Webhooks | Push notifications, configured per task | Webhook delivery, per subscription |

Phantom doesn't publish A2A tasks as events: follow a task with A2A's own
streaming or push notifications.

### Announce finished agent work

A research agent reviews studies as A2A tasks. The client that asked follows
its task, while a team dashboard and other agents want to hear about every
finished review. Emit once the task completes, in the
[worker](a2a.md#example-ecto-and-oban) that runs it:

```elixir
@description "A study review finished"
event "research.review_ready", emit_only: true, delivery: [:poll, :push, :webhook]
```

```elixir
MyApp.A2ATasks.emit!(ref, Task.status(:completed, "Review ready"))

Phantom.Event.emit(MyApp.MCP.Router, "research.review_ready",
  event_id: ref.task_id,
  data: %{task_id: ref.task_id, agent: ref.agent_id}
)
```

Subscribers that want the review fetch the task with `GetTask`, which checks
their access in `c:Phantom.A2A.Agent.get_task/2`.

### Start agent work from an event

A triage agent should look at every P1 incident another service announces.
Subscribe to its `incident.created` events by webhook, and delegate each one
to the agent with `Phantom.A2A.Client`:

```elixir
def perform(%Oban.Job{args: %{"message" => %{"eventId" => id, "data" => incident}}}) do
  {:ok, client} = Phantom.A2A.Client.new("https://agents.example.com/a2a/triage/agent-card.json")

  {:ok, _task} =
    Phantom.A2A.Client.send_message(client, "Triage incident #{incident["id"]}: #{incident["title"]}",
      return_immediately: true,
      metadata: %{"incident_event_id" => id}
    )

  :ok
end
```

The job is the one `MyApp.Agents.enqueue/3` inserts in
[Wake an agent with a webhook](#wake-an-agent-with-a-webhook).

## Testing

`Phantom.Test` dispatches the events methods to a session built with
`protocol_version: "2026-07-28"`:

```elixir
session = Phantom.Test.build_session(MyApp.MCP.Router, protocol_version: "2026-07-28")

%{cursor: cursor} = Phantom.Test.poll_events(session, "incident.created")
Phantom.Event.emit(MyApp.MCP.Router, "incident.created", event_id: "1", data: %{severity: "P1"})

assert %{events: [%{eventId: "1"}]} =
         Phantom.Test.poll_events(session, "incident.created", %{}, cursor: cursor)
```

For webhooks, build the session with `:principal` and use
`Phantom.Test.subscribe_events/4` and `Phantom.Test.unsubscribe_events/4`.
