## Unreleased

- **Breaking**: `[:phantom, :dispatch, :stop]` no longer has the `result` metadata,
  which was `{:noreply, session}` for every tool and prompt. Use `:outcome`,
  `:error_code`, `:error_message` and `:response_size` instead. No event has the
  result's content.
- **Breaking**: `runtime_eval` is now `execute_code`, and `mount_dev_tools` mounts it,
  beside `execute_sql`, with its `:timeout` and `:endpoint` options. Every tool of
  `mount_runtime_tools` is now read-only. `mount_dev_tools` runs any code and SQL, so
  mount it in development only.
- Security: what a tool or prompt sends after its request has ended is dropped. A
  handler that answered from another process after `:session_timeout`, or after the
  client cancelled, had its response, progress, logs or notifications written to the
  next request that Bandit served on the same HTTP/1.1 connection. Behind a proxy that
  reuses its connections to the server, that was another client's. `session.pid` is now
  a process of the request, which passes messages on and ends with the response, in
  `c:Phantom.Router.connect/2` too. The process that writes the response is
  `session.transport_pid`. `Phantom.Router.call_tool/4` leaves nothing in its caller's
  inbox when a tool answers after the timeout, and the session of an A2A request no
  longer sends to the process that serves it. Cowboy wasn't affected, as it starts a
  process for each request. (thanks @satoren)
- Security: a response to a request that isn't open is dropped, over HTTP and stdio: one
  with an ID the client didn't send, or a second one to the same request. It was written
  to the client. Pass `request.id` to `Phantom.Session.respond/3` as it is, since `1` and
  `"1"` are two IDs.
- Security: `resources/read` answers not found for a resource template that
  `Phantom.Session.allow_resource_templates/2` leaves out. It read the resource when the
  session was allowed another template with the same URI scheme.
- Security: `Phantom.App.Preview` renders HTML only from its own page. Any website open
  in the same browser could run a script as the origin that serves the preview.
- Security: `Phantom.Event.Webhook.DETSStore` creates its file's folder so that only
  the application's user can enter it. A folder that exists isn't changed: the store
  logs a warning when others have access to it, and `chmod 700` closes it.
- Security: a runtime tool reads each node once, however often a call names it in `nodes`.
  Each repeat was read again, so one call could take the memory or the database
  connections of many.
- Security: `runtime_trace` with the mode `messages_to` keeps only the sender and kind of
  each message. It kept a copy of up to 10,000 whole messages until the trace ended.
- Security: the label of a session's process has only the last 8 characters of the
  session's ID. Whoever has a whole one can act as that client.
- New: six runtime tools. The [Runtime Tools](guides/runtime_tools.md) guide describes
  each.
  - `runtime_system`: the OTP, Elixir, Phoenix and app versions, and every loaded
    application. It returns only the environment variables you name in `:env_keys`.
  - `runtime_os`: the machine's CPU, memory, swap and disks. It needs Erlang's `os_mon`.
  - `runtime_port`: one port or socket in detail, with its traffic, options, links and
    TLS connection.
  - `runtime_db_stats`: your database's statistics, such as index use, table sizes, cache
    hits and locks. It's mounted only with Ecto SQL, and needs `ecto_psql_extras`,
    `ecto_mysql_extras` or `ecto_sqlite3_extras`. `sql_text: true` adds the SQL.
  - `runtime_metrics`: your own `Telemetry.Metrics` over the last 10 minutes. Name them in
    `:metrics`, and add a `Phantom.Tools.Runtime.MetricsBuffer` to your supervision tree.
    Tags reach the model as they are.
  - `runtime_broadway`: Broadway's pipelines, with each stage's processes, options and
    messages waiting. It's mounted only with Broadway. Add a
    `Phantom.Tools.Runtime.BroadwayBuffer` to your supervision tree for the throughput,
    failures and times of the last 10 minutes.
- New: the earlier runtime tools read more. `runtime_ports` lists the sockets of Erlang's
  `socket` backend, and measures bytes per second with `window_ms`. For a port that runs a
  command, it now shows only the program, since the rest can hold a secret.
  `runtime_processes` takes `live_view`, finds a part of a label, registered name or
  initial call with `name`, ranks by `total_heap_size` and shows labels. `runtime_supervisors`
  lists the processes linked to a worker, and shows labels. `runtime_call_latency` shows the
  labels of callers. Labels reach the model as they are, so don't put a secret in one.
  Only the ID in a Phoenix socket's label is masked.
  `runtime_ets` lists DETS or Mnesia tables, or every kind, with `kind`, and says which of
  the others are Mnesia's.
  `runtime_trace` has a `durations` mode: the calls, p50, p95 and max of each function of a
  module, never an argument or a result. It refuses a module that is too busy to time.
  From your own code, `Phantom.Tools.Runtime.trace/2` takes `calls: true` for each call too,
  with its caller.
  `runtime_memory` has I/O, run queues and allocators. `runtime_oban` has
  each queue's jobs per minute with Oban Met.
- New: `mount_runtime_tools` and `mount_dev_tools` take `:except`, which mounts every tool
  but those named.
- New: read what the read-only runtime tools read from your own code, without an MCP
  session, such as with `Phantom.Tools.Runtime.memory/2`. These functions don't authorize
  the caller. See `Phantom.Tools.Runtime`.
- New: the Runtime Dashboard, read-only LiveView pages for people, in a package of its own,
  `phantom_mcp_dashboard`. Your router must enforce who may open it. See the
  [Runtime Dashboard](guides/runtime_dashboard.md) guide.
- New: `redact: true` on a tool or event `field` shows `**redacted**` instead of
  its value in `inspect/1`, logs, `[:phantom, :dispatch]` telemetry `params`,
  validation errors and crash reports. Handlers receive the real value. See the
  [Tools](guides/tools.md#redacting-sensitive-arguments) guide.
- Change: a client gets `Internal server error` when a tool, prompt or resource raises,
  instead of the exception's message, which can show your application's internals. The
  exception of a tool or prompt is now logged. Return `Phantom.Tool.error/1` for a
  failure the client should read about.
- Change: when a client calls a tool or an event type the router doesn't have,
  `[:phantom, :dispatch]` telemetry `params` and an inspected `Phantom.Request`
  show its arguments as `**redacted**`. So does the content of an elicitation's
  answer in a `tasks/update` request or a client's response.
- New: `[:phantom, :dispatch, :stop]` and `[:phantom, :dispatch, :exception]` have the
  request's outcome, client, `:principal`, response size, trace ID and span ID, and the
  `:error_message` that the client got, which isn't masked. See the
  [Deployment](guides/deployment.md#durations-and-outcomes) guide.
- New: `[:phantom, :task, :sent]`, `[:phantom, :elicitation, :requested]` and
  `[:phantom, :elicitation, :resolved]` telemetry. These and a request's have the
  `:mcp_session_id` that a client on `2026-07-28` sent. See
  `m:Phantom.Router#module-telemetry`.
- New: `[:phantom, :plug, :request, :rejected]` telemetry for a request that `Phantom.Plug`
  or `c:Phantom.Router.connect/2` turns away. See `m:Phantom.Plug#module-rejected-requests`.
- New: `[:phantom, :a2a, :push]` telemetry has the `attempt` and the `retries_left`, which
  `Phantom.A2A.Push.deliver/3` takes too. `[:phantom, :a2a, :push, :dropped]` is emitted for
  a push that Phantom drops without an attempt. See `Phantom.A2A.Push`.
- New: `Phantom.Session` has the `protocol_version` of a session negotiated with
  `initialize`.
- New: Phoenix is declared as an optional dependency, from version 1.6. An application without it
  doesn't get it.
- Fix: a `Phantom.App` renders on Phoenix 1.6. Every app raised, with or without a layout.
- Fix: `[:phantom, :dispatch, :stop]` telemetry is emitted when a request is
  answered, so its `duration` covers the tool or prompt. It was emitted before the
  handler had run. A request that raises emits only
  `[:phantom, :dispatch, :exception]`, now with a `duration`, and one whose handler
  throws or exits emits it too.
- Fix: an `Mcp-*` header that isn't valid UTF-8 is answered with a 400. It raised, before
  `connect/2` could refuse the request.
- Fix: a stream that closes after a tool or prompt emitted `[:phantom, :dispatch, :exception]`
  no longer emits `[:phantom, :dispatch, :stop]` for the same call, with the outcome
  `:cancelled`.
- Fix: a tool or prompt called in an HTTP batch is answered when another request
  follows it. The next request made Phantom forget it, and its response never came.
- Fix: streams over HTTP/2 on Bandit. Phantom took the messages in which Bandit has what
  the client does to a stream, so a response longer than the client's window stopped
  there, and Bandit reset a stream after some 100 events when the client updated its
  window for each. A client that resets its stream now ends the request, as
  `:cancelled`, and stops its tool. It ran on until `:session_timeout`.
- Fix: a `2026-07-28` request that finishes before anything is sent, such as with
  `Phantom.Session.finish/1`, is answered with an empty 200. HTTP/2 clients of Bandit
  were left waiting, and others got a closed connection or a 500. A request that
  crashes before then gets the web server's error response on Bandit too.

## 0.10.0-rc.1 (2026-12-22)

- New: six runtime tools. The [Runtime Tools](guides/runtime_tools.md) guide describes each.
  - `runtime_call_latency`: how long one GenServer's messages wait and take to handle, by
    request, and its callers, over a short window.
  - `runtime_errors`: the errors your application logged, grouped by who failed and why,
    without their messages. Add `Phantom.Tools.Runtime.ErrorBuffer` to your supervision tree
    to keep them between calls.
  - `runtime_phoenix`: endpoints, unreachable routes, LiveViews, channels and PubSub
    subscribers. It masks IDs and tokens in topics, or as your `:mask_topic` does. It's
    mounted only with Phoenix.
  - `runtime_db_pool`: who holds each connection of a DBConnection pool, and who waits for
    one and how long.
  - `runtime_telemetry`: how long requests, LiveView callbacks, channel messages, Ecto
    queries, Oban jobs and HTTP calls took, over a short window.
  - `runtime_oban`: each queue's jobs and producers, and the jobs that are stuck, retrying
    or discarded, without their args. It's mounted only with Oban. `:oban` names the instance.
- New: `runtime_eval` recompiles changed code first. `execute_sql` finds your Phoenix app's
  repo. `get_source_location` takes `dep:name` for a dependency's folder, and `get_logs`
  takes `regex`.
- New: `Phantom.Session` has the `endpoint` that served the request, from
  `Phantom.Plug`. Runtime and dev tools take an `endpoint:` option.
- New: `config :phantom_mcp, :group` sets the options of the Group that Phantom
  starts, such as a longer `:replicated_anti_entropy_interval` so an idle
  application wakes less often. See the
  [Deployment](guides/deployment.md#persistent-streams) guide.
- Change: Ecto is a new optional dependency. An application that uses it needs 3.12 or later.

## 0.10.0-rc.0 (2026-12-20)

- **Breaking** Phantom depends on [Group](https://hex.pm/packages/group)
  and requires Elixir 1.19 or later, which Group requires.
- **Breaking** `Phantom.Tracker` runs on Group instead of `Phoenix.Tracker`,
  and what a client declares in `initialize` reaches the other nodes through
  Group instead of PubSub. GET streams, resource subscriptions and list-change
  notices no longer need `pubsub:` or a `Phantom.Tracker` child. Group uses
  Erlang distribution, so nodes that cluster only through a PubSub adapter
  such as Redis must also connect with Erlang distribution. `Phantom.Stdio`
  starts Phantom's application, for escripts built with `app: nil`.
- **Deployment note** Nodes on 0.9 and 0.10 don't share streams, so during a rolling
  deploy a request may not reach its session's stream on a node of the other
  version. A job queued on 0.10 with a `Phantom.Session.progress_ref/1` raises
  on a 0.9 node, which expects the ref to name a PubSub.
- **Breaking (Tests)** A session from `Phantom.Test.build_session/2` acts like an HTTP
  one without `pubsub`: it advertises resource subscriptions, list-changed
  notifications and logging. Setting the log level or subscribing to a
  resource with it, from a handler or from the test, returns `:ok` at once
  instead of `:error` after 5 seconds.
- **Breaking (A2A)** Set a session's principal with `Phantom.Session.put_principal/2`
  instead of `session.assigns[:request_state_principal]`. `requestState` and
  `subscriptions/listen` read it from `session.principal`.
- **Breaking (aligning with spec)** A JSON-RPC batch over Streamable HTTP from a client whose
  `MCP-Protocol-Version` is `2025-06-18` or `2025-11-25` gets
  `400 Bad Request`, since MCP 2025-06-18 removed batching. Batches without
  the header, or on `2024-11-05` and `2025-03-26`, are still accepted.
- New: runtime tools, which let an agent inspect your running application, on one node or
  several. Add them to your router with `mount_runtime_tools`, and pick some with `:only`.
  All but `runtime_eval` are read-only and collect metadata only. The
  [Runtime Tools](guides/runtime_tools.md) guide describes each.
  - `runtime_memory`: memory by category, and counts against their limits.
  - `runtime_processes` and `runtime_process`: the processes with the most memory, reductions
    or messages waiting, and one in detail, never its state.
  - `runtime_ets`: ETS tables with their size and memory, never their contents.
  - `runtime_ports`: ports and sockets with their addresses and traffic.
  - `runtime_supervisors`: your applications' supervision trees.
  - `runtime_trace`: who sends to a process, calls per function, or a process's exits.
  - `runtime_eval`: runs any code. Mount it only for callers you'd give a remote console.
- New: `mount_dev_tools` adds `get_docs`, `get_source_location`, `get_logs` and
  `execute_sql`, for development only. `get_logs` needs `Phantom.Tools.Dev.LogBuffer` in your
  supervision tree, and `:repo` names the Ecto repos of `execute_sql`.
- New: `Phantom.Webhook.Client`, a behaviour for the HTTP client that
  `Phantom.Webhook` posts with. `Phantom.Webhook.Client.Mint` is the default
  and posts as `Phantom.Webhook.post/3` did. Set your own with
  `config :phantom_mcp, :webhook_client, MyApp.WebhookClient`.
- New, experimental: the Events extension (`io.modelcontextprotocol/events`)
  under MCP `2026-07-28`. Declare event types with `Phantom.Router.event/2`, and
  clients receive them with `events/poll`, `events/stream`, or signed webhooks
  (`events/subscribe`). Webhook subscriptions are kept in memory, or across restarts with
  `Phantom.Event.Webhook.DETSStore`. See the [Events](guides/events.md) guide.
- Fix: `tool :name, Handler` with a handler module and no options or `do`
  block raised `must provide a module or function handler`.
- Deprecated: `pubsub:` on `Phantom.Plug`, `Phantom.Stdio`,
  `Phantom.Test.start/1` and `Phantom.Test.build_session/2`, and the
  `{Phantom.Tracker, pubsub_server: ...}` child. They do nothing and log a
  warning once. Phantom 0.11 removes them. `Phantom.A2A.Plug` still uses
  `pubsub:`. A progress ref made before 0.10, which names a PubSub, still
  delivers progress.
- Fix: With `validate_session: true`, a request for a session that another
  node has just initialized is no longer answered `404 Not Found` before the
  session reaches this node. Phantom waited for it only with `pubsub:`.
- Fix: A batch of only notifications and responses gets `202 Accepted` with
  no body, as MCP 2025-03-26 requires, instead of an SSE stream.
- Fix: A JSON-RPC batch that holds a notification or a client response no
  longer crashes the session with `FunctionClauseError`. Phantom sends nothing
  back for them, as JSON-RPC requires, and answers the other requests in the batch.
- Fix: A notification method sent with an `id`, such as
  `notifications/cancelled` sent as a request, gets `-32601 Method not found`,
  with `404 Not Found` under MCP `2026-07-28`, and cancels nothing. Over stdio
  it got no answer.
- Fix: Phantom compiles again without the optional `:mint` dependency. In
  0.9.0 `use Phantom.A2A.Agent` raised at compile time without Mint, and
  Phantom's own `Phantom.A2A.Bridge` uses it, so no project could compile
  Phantom without Mint. `use Phantom.A2A.Agent` no longer checks for Mint.

## 0.9.0 (2026-11-30)

- **Breaking** A2A agents now require the optional `{:mint, "~> 1.10"}`
  dependency, and `use Phantom.A2A.Agent` raises without it.
- New: `Phantom.Webhook` POSTs to URLs that clients give the server. It
  checks each URL, connects only to the public address it checked, doesn't
  follow redirects, and opens a new connection for each request. `post/3`
  can read a 2xx answer's body with `:max_body_bytes`, for verification
  handshakes, and `error_category/1` names network errors. Requires
  `{:mint, "~> 1.10"}`. `Phantom.A2A.Push` now uses it.
- Fix: push notifications are now sent with Mint instead of `:httpc`. A
  webhook that answered with a status other than 2xx, or with a 2xx body
  past `:max_body_bytes`, could make the server hold the whole body in
  memory until the request timed out. Phantom now reads only the status of
  such answers and stops reading at the limit. Each delivery also opens its
  own connection: `:httpc` could reuse a TLS connection verified for one
  webhook host to post to another host at the same address.
- Fix: `tool :name do ... end` and `tool :name, Handler do ... end` now
  compile. Before, a `do` block needed at least one option before it, so a
  tool described with `@description` could not use the field DSL.
- Fix: a session that agreed on a session-based protocol version in
  `initialize` keeps using it when later requests send an
  `MCP-Protocol-Version: 2026-07-28` header, as does `initialize` itself sent
  with that header. Phantom now saves the agreed version with the session.
- Docs: the README is now a short quick start, and its documentation moved
  into guides: Getting Started, Tools, Prompts, Resources, Authentication,
  Elicitation, Testing, Deployment, and Protocol Support. Examples that did
  not compile, such as `tool :name do` without options, are fixed.
- Fix: `initialize` now only agrees on a session-based protocol version. A
  client asking for `2026-07-28` (or a version Phantom does not know) is
  answered with `2025-11-25` instead of having its version echoed back or
  rejected. Echoing `2026-07-28` made clients send legacy requests with an
  `MCP-Protocol-Version: 2026-07-28` header, which Phantom then rejected with
  `params._meta.io.modelcontextprotocol/protocolVersion is required`.

## 0.8.0 (2026-11-04)

- New: the `:extensions` option on `use Phantom.Router` adds extensions your
  router supports to `capabilities.extensions` in `initialize` and
  `server/discover`, such as `io.modelcontextprotocol/oauth-client-credentials`.
- New: the [OAuth Client Credentials guide](guides/oauth_client_credentials.md),
  for machine clients that authenticate with the `client_credentials` grant.
- New: serve [A2A](https://a2a-protocol.org) v1.0 agents. Declare them in a
  router with `agent "research", MyApp.Agents.Research`, implement them with
  `Phantom.A2A.Agent`, and serve them with `Phantom.A2A.Plug` over the
  JSON-RPC and HTTP+JSON bindings, streaming over SSE with a pubsub. Agents store their own tasks and report
  progress with `Phantom.A2A.publish/2`, numbering events with
  `Phantom.A2A.Events.apply/2` so a client that subscribes mid-task gets no
  duplicates. `Phantom.Session.allow_agents/2`
  limits agents per session, and `Phantom.A2A.Test` drives agents in tests.
  Routes with path params, such as `agent ":org/:agent_key", Mod, :resolve`,
  serve agents found at runtime. Agents with `push_notifications: true`
  push each event to clients' webhooks, which Phantom checks against private
  networks. Agents can offer an extended card (`extended_card: true`) and
  declare protocol extensions, and requests and push deliveries emit
  `[:phantom, :a2a, :dispatch]` and `[:phantom, :a2a, :push]` telemetry spans.
  Phantom passes the A2A conformance suite (ACTS) on both bindings, apart from
  its client tests.
- New: the [A2A guide](guides/a2a.md), with storing tasks in Ecto, running
  them with Oban, and retrying push deliveries.
- New: `Phantom.A2A.Client` calls A2A agents over either binding, with the
  optional `{:req, "~> 0.5"}` dependency. With it, Phantom passes every ACTS
  test on both bindings.
- New: `c:Phantom.Router.list_agents/2` lists the agents a session may use.
- New: `Phantom.A2A.Bridge` serves a router's MCP tools as an A2A agent.
  Mount it with `agent "tools", Phantom.A2A.Bridge`, and clients call a tool
  with a data part naming it. Tools that answer with a `Phantom.Tasks` become
  A2A tasks backed by the router's task callbacks, and A2A clients waiting on
  them get each `Phantom.Tracker.notify_task_updated/1`.
- New: `Phantom.Router.call_tool/4` takes `tasks: true` to let a tool answer
  with a `Phantom.Tasks`.
- New: `c:Phantom.A2A.Agent.card/2` adjusts an agent's card for its route.
- New: `Phantom.Router.call_tool/4` calls a router's tool from your own code,
  such as an A2A agent answering with the tools the router already has.

## 0.7.3 (2026-10-18)

- Fixup canceling work due to inactivity

## 0.7.2 (2026-10-17)

- Tool and prompt handlers run with the dispatching process in `$callers`, as
  in a `Task`. Mocking and stubbing libraries and the Ecto SQL sandbox, which
  find their owner through `$callers`, now reach handlers called with
  `Phantom.Test` without global or shared mode.
- `Phantom.Plug` no longer calls `c:Phantom.Router.connect/2` after it has
  already rejected a request, such as a `POST` without a JSON body or a CORS
  preflight. A `connect/2` that rejected the request too raised
  `Plug.Conn.AlreadySentError`.

## 0.7.1 (2026-10-08)

- A GET SSE stream for a session that already has one replaces it instead of
  being refused with `409 Conflict`. A client that drops its stream is not
  noticed until the next write, so its reconnect was refused, failing clients
  such as Cursor.
- A tool error reply (`isError: true`) from a tool with an `output_schema` is
  no longer checked against the schema. The client gets the tool's error text
  instead of `Invalid tool output: $: expected object`.

## 0.7.0 (2026-10-04)

- New: the Tasks extension (`io.modelcontextprotocol/tasks`) under MCP
  2026-07-28. A tool returns `{:reply, %Phantom.Tasks{}, session}` to answer
  with a task, and the router implements `c:Phantom.Router.get_task/2`, and
  optionally `update_task/3`, `cancel_task/2`, and
  `authorize_task_subscriptions/2`, for `tasks/get`, `tasks/update`, and
  `tasks/cancel`. Phantom does not store tasks. See the Tasks guide for Ecto
  and Oban examples.
- New: `Phantom.Session.tasks_supported?/1`, and
  `Phantom.Tracker.notify_task_updated/1`. Each `subscriptions/listen` stream
  that follows the task fetches it with `get_task/2` and sends
  `notifications/tasks`.
- New: `Phantom.Test.get_task/3`, `update_task/4`, `cancel_task/3`,
  `assert_task/2`, and a `:tasks` option for `call_tool/4`.
- New: `Phantom.Session.progress_ref/1` returns a JSON-safe reference to the
  current request. `Phantom.Session.notify_progress/4` accepts it, so a job
  on any node can report progress to a waiting `tools/call` or `prompts/get`
  through PubSub.
- New: `Phantom.Elicit.to_input_request/1` renders one embedded
  `elicitation/create` request to place under your own `inputRequests` key,
  such as a task's input requests.
- New: `Phantom.Request.missing_task_capability/0`, the error for a tool that
  only runs as a task when the client did not declare the extension.
- `Phantom.Request.missing_capability/1` accepts a `ClientCapabilities` map,
  for capabilities whose names contain dots.
- New: Skills, with the MCP Skills extension (`io.modelcontextprotocol/skills`).
  `Phantom.Router.skill/3` routes a `skill://` path to an action that returns a
  `Phantom.Skill`, and `Phantom.Skill.embed_skills/1` compiles skill
  directories, rendering `.eex` files with assigns. Phantom serves
  `skills/list`, `skills/get`, `resources/read`, and `resources/directory/read`.
  Files render lazily, and caching is opt-in with `Phantom.Skill.with_cache/2`.
  `c:Phantom.Router.list_skills/2` decides which skills `skills/list` returns.
  `Phantom.Cache.add_skill/2` adds a skill at runtime. The `skill://` scheme is
  reserved for skills. Parsing `SKILL.md` frontmatter needs the optional
  `:yamerl` dependency. See the Skills guide.

Streamable HTTP transport fixes for the protocol versions before 2026-07-28:

- New: `Phantom.Plug` option `validate_session: true` answers `404 Not Found`
  to a request whose `mcp-session-id` the server did not issue, or that was
  terminated with `DELETE`, so the client initializes again. It is off by
  default because Phantom only keeps sessions in memory; apps that persist
  sessions keep answering `{:not_found, message}` from `connect/2`.
- Reject requests with an unsupported `MCP-Protocol-Version` header with
  `400 Bad Request`. Requests without the header are still accepted.
- Respond `200 OK` instead of `202 Accepted` when opening a GET SSE stream.
- Respond `406 Not Acceptable` to GET requests whose `Accept` header excludes
  `text/event-stream`. A missing `Accept`, `text/*`, or `*/*` is allowed.
- Accept a client's JSON-RPC error response (for example, to
  `elicitation/create`) with `202 Accepted`. The waiting `Session.elicit/3`
  returns `:error`; it used to wait until it timed out. Over stdio too.
- Respond `400 Bad Request` to an invalid JSON-RPC response instead of
  `202 Accepted`.
- Allow `DELETE` in CORS `access-control-allow-methods`.
- Stop using JSON-RPC ids as SSE event ids, since SSE event ids must be unique
  within a session.

## 0.6.0 (2026-10-04)

- New: `Phantom.Test` for unit-testing MCP routers without an HTTP transport.
  `build_session(router, protocol_version: "2026-07-28")` tests the stateless
  protocol; `expect_elicit/1` answers its `input_required` results.
- New: `c:Phantom.Router.authorize_resource_subscriptions/2` authorizes
  resource subscriptions (`resources/subscribe` and `subscriptions/listen`)
  and is re-checked before each update notification. Resources are allowed by
  default.
- New: `Phantom.Tracker.notify_resources_updated/1` notifies a batch of
  updated resources with one authorization call per subscribed session.
- New: `Phantom.Prompt.input_required/1`. Prompt handlers can return an
  `input_required` result under MCP 2026-07-28.
- Session messages reach the session's stream on any node immediately.
  `logging/setLevel`, `resources/subscribe`, `resources/unsubscribe`, and
  client logs used to fail or be lost when they reached a node before
  `Phantom.Tracker` had replicated the session from another node; they now
  go through a per-session PubSub topic in that case.
- `logging/setLevel` replies once the level is applied, and no longer writes
  an empty `{}` event to the session stream.
- `notifications/cancelled` reaches the request it names: a session's
  in-flight `tools/call` or `prompts/get`, or a stateless
  `subscriptions/listen` stream sent by the same principal
  (`session.assigns[:request_state_principal]`). It used to be cast to the
  cancellation's own request process and crashed it.
- An HTTP `DELETE` closes the session's open streams on every node; it
  previously only untracked streams on the node that received it.
- The `initialize` response stream closes after the response, as the spec
  recommends. Server-initiated messages (notifications, logs, resource
  updates) go to the session's GET stream; clients that never open one no
  longer receive them on the `initialize` stream. A client's GET stream no
  longer gets 409 because the `initialize` stream held the session.
- New: `Phantom.Plug` `:hosts` option rejects requests whose `Host` header is
  not allowed (403), protecting servers bound to localhost from DNS
  rebinding. Defaults to `:all`.
- Origin validation accepts requests without an `Origin` header. Only
  browsers send one, so validation previously rejected every non-browser
  client unless it was turned off.
- Map-based `input_schema` and `output_schema` reach clients as given, so
  `$schema`, `$defs`, `$ref`, `allOf`, `if`/`then`/`else`,
  `additionalProperties`, and other JSON Schema keywords are kept. They
  previously raised at compile time or were dropped.
- `Session.elicit/3` re-entry passes the accepted content to the resumed
  handler under every protocol version. Before 2026-07-28 it passed the whole
  client response, so resume clauses never matched and the handler asked the
  user again indefinitely.
- Elicitation enums keep their `default`, and titled multi-select enums use
  `items.anyOf` as the spec requires (was `items.oneOf`, which clients
  rejected).
- New: `connect/2` may return `{:not_found | 404, message}` to answer with
  HTTP 404. Record terminated sessions in `terminate/1` and reject them this
  way, as the MCP spec requires 404 for a terminated session ID.
- Resource URIs keep their host. `resource "https://example.com/x/:id", ...`
  now advertises `https://example.com/x/{id}` and `resource_uri/3` builds
  `https://example.com/x/1` (both previously dropped the host), and only
  URIs with that host match it (previously any host did). Host-only URIs
  such as `myapp://settings` can now be defined, and reading an unknown one
  returns "Resource not found" instead of crashing.
- MCP 2026-07-28 fixes found by the conformance suite:
  - -32021 errors name `requiredCapabilities` as a ClientCapabilities object
    and are sent with HTTP status 400.
  - A `MCP-Protocol-Version` header that disagrees with `_meta` is a -32020
    header mismatch, checked before the -32022 unsupported version.
  - Whitespace around `Mcp-*` header values is ignored, and a value is only
    decoded as Base64 when it has both the `=?base64?` prefix and `?=` suffix.
- Initial support for MCP 2026-07-28 stateless core. `Phantom.Session.elicit/3`
  uses true stateless re-entry: the handler returns
  `{:noreply, Session.elicit(session, elicit, state: %{...})}`, Phantom
  authenticates and encrypts that state into `requestState`, and any node can
  re-invoke the handler with `session.state` populated. Inline `await: true`,
  and `Session.elicit/3` from a process the handler started, work under both
  protocols: under stateless core the process waits on its node while the
  client answers an `input_required` result, and the follow-up call resumes it.
  - `Phantom.Tool.input_required/2` is the lower-level builder for
    constructing an `input_required` result map directly (skipping Task
    suspension).
  - Existing legacy code that called `Session.elicit/3` without opts
    continues to work unchanged — the default under legacy is still inline
    blocking.
- Tools/call now always dispatches in a spawned Task. Tool crashes are
  isolated to the Task (the HTTP/session process keeps serving) and
  surface via the `[:phantom, :dispatch, :exception]` telemetry event.
- New: `Phantom.Session.respond_error/3` finalizes a pending request with
  a JSON-RPC error from an async task.
- New: `Phantom.Router` accepts `:secret_key_base` and `:request_state_salt`
  for the encrypted `requestState` codec. Both required when supporting
  MCP `2026-07-28`.
- New: `Phantom.RequestState` (Plug.Crypto-backed encode/decode of the
  continuation blob) and `Phantom.Session.stateless?/1` predicate.
- New: `Phantom.Request.with_cache/2` annotates any result with `ttlMs` /
  `cacheScope`.
- W3C trace context (`traceparent` / `tracestate` / `baggage`) from `_meta`
  is automatically surfaced on the `[:phantom, :dispatch]` telemetry span
  under `metadata.trace_context`. Wire your tracer to that event (see
  "Distributed tracing" in the README).
- MCP `2026-07-28` adds three optional headers — `mcp-protocol-version`,
  `mcp-method`, `mcp-name` — that upstream infrastructure (load balancers,
  WAFs, gateways) can route on without inspecting the JSON-RPC body.
  Phantom passes them through; no server-side configuration needed.

### For existing users

**If you only target legacy MCP clients (≤ 2025-11-25):** your existing
code works unchanged. No changes required. The protocol-aware default for
`Session.elicit/3` preserves the historical inline-blocking behavior on
legacy.

```elixir
# Existing handler — unchanged, still works.
def my_tool(params, session) do
  case Session.elicit(session, @elicit_name) do
    {:ok, %{"action" => "accept", "content" => content}} ->
      {:reply, Tool.text("Hello \#{content["name"]}"), session}

    {:ok, _rejected} ->
      {:reply, Tool.error("Rejected"), session}

    :not_supported ->
      {:reply, Tool.text("Hello stranger"), session}
  end
end
```

**If you want to also support modern MCP `2026-07-28` clients:**

*Step 1.* Add `:secret_key_base` and `:request_state_salt` to your router.
Phantom encrypts the multi-round-trip `requestState` blob with `Plug.Crypto`;
nodes serving the same router must share both values.

```elixir
use Phantom.Router,
  name: "MyApp",
  vsn: "1.0",
  secret_key_base: Application.compile_env(:my_app, :secret_key_base),
  request_state_salt: "myapp request_state v1"
```

- `:secret_key_base` is a high-entropy binary ≥ 64 bytes. Generate one with
  `:crypto.strong_rand_bytes(64) |> Base.encode64()`.
- `:request_state_salt` is a stable string of your choosing — it's the HKDF
  salt used to derive a key specifically for requestState blobs. Doesn't
  need to be secret, but rotating it invalidates all in-flight blobs.

The router raises at compile time if the key is too short, if one is set
without the other, and warns if both are missing while tools or prompts
are defined.

*Step 2.* Pick a migration shape for your `Session.elicit/3` calls.
Existing calls without `:await` work under legacy because legacy defaults
to inline blocking, but the same call under `2026-07-28` would return the
re-entry tagged tuple instead — which your existing `case {:ok, _}`
clauses don't match.

The smallest change is to add `await: true` everywhere you currently call
`Session.elicit/3` for blocking behavior:

```elixir
# Before: implicit inline blocking, legacy-only
{:ok, response} = Session.elicit(session, elicit)

# After: explicit inline blocking, under either protocol
{:ok, response} = Session.elicit(session, elicit, await: true)
```

Under `2026-07-28`, `await: true` keeps the process waiting on its node
until the client's follow-up call; re-entry (below) keeps nothing in memory.

### Recommendation for new PhantomMCP users targeting modern MCP clients

For greenfield code, use the **re-entry pattern** rather than `await: true`.
Re-entry is the natural shape for stateless: the handler is invoked again
with `session.state` populated, no suspended Task, no `Phantom.Tracker`
required for cross-node routing.

```elixir
use Phantom.Router,
  name: "MyApp",
  vsn: "1.0",
  secret_key_base: Application.compile_env(:my_app, :secret_key_base)

tool :delete_file do
  field :path, :string, required: true
end

# Resume clause — runs on the second invocation.
def delete_file(
      %{"confirm" => "yes"},
      %Phantom.Session{state: %{step: :confirming, path: path}} = session
    ) do
  File.rm!(path)
  {:reply, Tool.text("Deleted \#{path}"), session}
end

def delete_file(%{"confirm" => _}, session),
  do: {:reply, Tool.text("Cancelled"), session}

# First-call clause — ask the client.
def delete_file(%{"path" => path}, session) do
  {:noreply,
   Phantom.Session.elicit(
     session,
     Phantom.Elicit.form(%{
       message: "Really delete \#{path}?",
       requested_schema: [
         %{name: "confirm", type: :enum, enum: ["yes", "no"], required: true}
       ]
     }),
     state: %{step: :confirming, path: path}
   )}
end
```

Why re-entry over inline `await: true`:

- **Truly stateless on the wire** — `state` is encrypted into `requestState`
  and travels with the client. Any node can serve any follow-up call, and a
  node restart loses nothing; an inline `await: true` waits in a process that
  a restart or `:timeout` ends.
- **No resource pinning** — re-entry has no in-memory state between requests.
- **Pattern-match clarity** — the resume clause is a function head, not a
  `case` block buried in the middle of a function.
- **Multi-step state machines** read naturally — each step is its own
  re-entry clause matching on a different `step` atom.

Reserve `await: true` for cases where the inline ergonomics are
genuinely simpler (short interactions, no multi-step flow, no need for
distribution beyond one node).

## 0.5.3 (2026-09-04)

- Switch UUID dependency from `uuidv7` to `uuid_v7` to avoid module name
  collisions with other Hex packages that also define `UUIDv7` (e.g. when used
  alongside `posthog`). Call sites are unchanged (`UUIDv7.generate/0`).

## 0.5.2 (2026-08-20)

- Remove `Connection: keep-alive` in response headers in SSE stream. This is
handled in other infrastructure. (thanks @merhard)
- Omit `nextCursor` in pagination responses if there are no more. Simply the
presence, even if null, can trip up clients. (thanks @merhard)
- Allow standalone `Phantom.Tool.JSONSchema` modules. (thanks @merhard)

## 0.5.1 (2026-08-11)

- Fix Resource subscriptions' responses when they have empty responses. (thanks
  @merhard)

## 0.5.0 (2026-07-27)

- Add `Phantom.App` which represents a Plug for mounting MCP Apps, which are
embedded and self-contained resources in desktop clients.
- Fix 202 response for SSE connections for notifications (thanks @anagrius)

## 0.4.5 (2026-04-29)

- Fix `Plug.Conn.AlreadySentError` when a second SSE GET arrives for an
  existing session. The conflict response (`409 -32000`) is now returned
  cleanly without attempting to write streaming headers on the sent conn.

## 0.4.4 (2026-04-13)

- Defend from potential elicitation replication lag
- Track Elicitations to ensure duplicate requests are not sent

## 0.4.3 (2026-04-03)

- Fix invalid response when client request an invalid resource_uri

## 0.4.2 (2026-04-03)

- Elicitation requests can use the POSTs connection. This should fix hung-up elicitations.
- Phoenix.Tracker can take some time to replicate, so add retries when session metadata is not available
- Improve cross-nodes tests

## 0.4.1 (2026-04-02)

- Add additional Logging when dispatching requests to unalive PIDs
- Catch exits due to calling unalive PIDs (thanks @davydog187)
- Fix Phantom.Tracker
- Fixup dialyzer specs
- Providing nil to binary response content (eg, image, audio) will now raise instead of encoding `<<>>`.

## 0.4.0 (2026-03-27)

- Add `Phantom.Stdio` adapter for local-only clients (e.g. Claude Desktop).
  Add `{Phantom.Stdio, router: MyApp.MCP.Router}` to your supervision tree.
  See `Phantom.Stdio` for more details.
- Add `Phantom.Icon` support for server info, tools, and prompts per MCP
  2025-11-25 specification. Icons can be set at the router level with
  `use Phantom.Router, icons: [...]` or per-tool/prompt.
- Server now declares support for MCP spec `2025-11-25`.
- Elicitation support is fully implemented. `Phantom.Session.elicit/3` now
  blocks until the client responds (with configurable timeout) and works
  across both HTTP and stdio transports. See `Phantom.Elicit`.
- `Phantom.Tracker` now works without `phoenix_pubsub` for stdio transport,
  falling back to process dictionary for session metadata.
- Fixed bugs with rendering embedded_resources
- New tool DSL with `do` block to provide input schemas using an
  Ecto.Schema-like syntax. For example, before you had to manually write
  the JSONSchema input schema:

  ```elixir
  tool :validated_echo_tool,
    description: "Echo with validation",
    input_schema: %{
      required: ~w[message],
      properties: %{
        message: %{type: "string", description: "Foo bar"},
        count: %{type: "integer", description: "Foo bar"},
        tags: %{type: "array", items: %{type: :string}, description: "Foo bar"}
      }
    }
  ```

  But now you can declare it with a `do` block:

  ```elixir
  tool :validated_echo_tool, description: "Echo with validation" do
    field :message, :string, required: true, description: "Foo bar"
    field :count, :integer, default: 1, description: "Foo bar"
    field :tags, {:array, :string}, description: "Foo bar"
  end
  ```

  The `do` block also supports nested maps, custom validators, and all
  JSON Schema types. The old map-based `input_schema` syntax continues
  to work. See `Phantom.Tool.JSONSchema` for more info.

## 0.3.4 (2026-02-24)

- **Breaking** When using `Phantom.Plug`, pass the `conn` to the router connect
  callback instead of a map with params and headers keys. Upgrade and make this
  adjustment in your connect callback:

  ```elixir
  # Before
  def connect(session, context) do
    %{params: params, headers: headers} = context
    # ...
  end

  # After
  def connect(session, conn) do
    %{query_params: params, req_headers: headers} = conn
    # ...
  end
  ```

## 0.3.3 (2026-02-22)

- Fixup Cache key mismatch
- Fixup updating state in async returns
- Fixup running without `phoenix_pubsub`

## 0.3.2 (2025-07-04)

- Fix error message referring to wrong arity.
- Allow nil origin when Plug options is set to `origins: :all`.
- Better error handling when `Phantom.Tracker` is not in the supervision tree. Phantom.MCP will now emit a Logger warning when Phantom.Tracker can be used, but is not in the supervision tree.
- Fix terminate bug introduced in 0.3.1

## 0.3.1 (2025-07-03)

- Add `[:phantom, :plug, :request, :terminate]` telemetry event.
- Improve docs

## 0.3.0 (2025-06-29)

- Move logging functions from `Phantom.Session` into `Phantom.ClientLogger`.
- Rename `Phantom.Tracker` functions to be clearer and more straightforward.
- Consolidate distributed logic into `Phantom.Tracker` such as PubSub topics.
- Add ability to add tools, prompts, resources in runtime easily. You can call
  `Phantom.Cache.add_tool(router_module, tool_spec)`. The spec can be built with
  `Phantom.Tool.build/1`, the function takes a very similar shape to the corresponding macro from `Phantom.MCP.Router`. This will also trigger notifications to clients of tool or prompt list updates.
- Handle paginatin for 100+ tools and prompts.
- Change `connect/2` callback to receive request headers and query params from the Plug adapter. The signature is now `%{headers: list({header, value}), params: map()}` where before it was just `list({header, value})`.
- `Phantom.Tool.build`, `Phantom.Prompt.build` and `Phantom.ResourceTemplate.build` now do more and the `Phantom.Router` macros do less. This is so runtime can have a consistent experience with compiled declarations. For example, you may `Phantom.ResourceTemplate.build(...)` with the same arguments as you would with the router macros, and then call `Phantom.Cache.add_resource_template(...)` and have the same affect as using the `resource ...` macro in a `Phantom.Router` router.
- Fixed building tool annontations.
- Fixed resource subscription response and implemented unsubscribe method.
- Improve documentation

## 0.2.3 (2025-06-24)

- Fix the `initialize` request status code and headers. In 0.2.2 it worked
with mcp-inspector but not with Claude Desktop or Zed. Now it works with all.

## 0.2.2 (2025-06-22)

- Fix the `initialize` request. It should have kept the SSE stream open.
- Fix bugs

## 0.2.1 (2025-06-21)

- Fix default `list_resources/2` callback and default implementation.

## 0.2.0 (2025-06-17)

Phantom MCP released!
