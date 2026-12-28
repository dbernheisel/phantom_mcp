## Unreleased

- Fix: `get_docs` and `get_source_location` find a module that isn't loaded yet. They
  answered that it isn't loaded when a part of its name wasn't an atom.
- Fix: `runtime_phoenix` shows `server: true` for an endpoint that `mix phx.server`
  serves. It read only the endpoint's own `:server` setting.
- Fix: `runtime_process` shows a port that a process monitors by its name as the port's
  ID. It showed the name, which reads as a process's.
- Fix: `runtime_supervisors` returns a row with an `error` for a supervisor that doesn't
  answer, beside the other rows. One such supervisor left its node with only a timeout.
- Fix: `runtime_ports` counts the bytes of a TCP or UDP socket of the default `inet` backend.
  Its `input` was always 0.
- Fix: `runtime_ports` and `runtime_port` count the files sent with `:file.sendfile/2` from a
  socket of the `socket` backend. Erlang doesn't count them for the `inet` backend.
- Fix: `[:phantom, :dispatch, :stop]` telemetry is emitted when a request is
  answered, so its `duration` covers the tool or prompt. It was emitted before the
  handler had run. A request that raises emits only
  `[:phantom, :dispatch, :exception]`, now with a `duration`, and one whose handler
  throws or exits emits it too.
- Fix: a tool or prompt called in an HTTP batch is answered when another request
  follows it. The next request made Phantom forget it, and its response never came.
- New: `mount_runtime_tools` and `mount_dev_tools` take `:except`, which mounts every tool
  but those named.
- New: `Phantom.Tools.Runtime.processes/2` takes `"direction"`, and with `"asc"` ranks the
  smallest first. The `runtime_processes` tool doesn't have it.
- New: `ets/2`, `ports/2` and `errors/2` of `Phantom.Tools.Runtime` take `"direction"` too,
  and sort by names, nodes, owners, types, states, addresses and where an error was. An
  `"order_by"` that they don't have is `{:error, message}`: it raised, or sorted by nothing.
  The tools still rank by the same numbers.
- New: `runtime_ports` and `Phantom.Tools.Runtime.ports/2` take `window_ms`. Each row then
  has the bytes in and out during the window and per second, and `input` and `output` rank
  by the bytes per second.
- New: `Phantom.Tools.Runtime.db_repos/2` reads which Ecto repos `db_stats/2` can
  ask on each node.
- New: `runtime_oban`'s `queues` says how much of its limit each queue uses and
  how many of its producers are paused. With Oban Met, it also says how many
  jobs finish and fail per minute, and the p95 of how long they run and wait.
- Security: `Phantom.Event.Webhook.DETSStore` creates its file's folder so that only
  the application's user can enter it, when the folder doesn't exist. Other users
  could read clients' signing secrets while DETS repaired the file. A folder that
  exists isn't changed, including one an earlier version created: the store logs a
  warning when others have access to it, and `chmod 700` closes it.
- **Breaking**: `[:phantom, :dispatch, :stop]` no longer has the `result` metadata,
  which was `{:noreply, session}` for every tool and prompt. `Phantom.Router`'s docs
  listed other metadata that it didn't have.
- New: `[:phantom, :dispatch, :stop]` and `[:phantom, :dispatch, :exception]` have the
  request's outcome, client, response size, trace ID and span ID. The trace ID is the
  client's or OpenTelemetry's when there is one. See the
  [Deployment](guides/deployment.md#durations-and-outcomes) guide.
- New: `[:phantom, :task, :sent]`, `[:phantom, :elicitation, :requested]` and
  `[:phantom, :elicitation, :resolved]` telemetry. See
  `m:Phantom.Router#module-telemetry`.
- New: `[:phantom, :a2a, :push]` telemetry has the `attempt` and how many
  `retries_left` there are, and `[:phantom, :a2a, :push, :dropped]` is emitted for a push
  that Phantom drops without an attempt. An application that delivers pushes itself can
  pass both to `Phantom.A2A.Push.deliver/3`. See `Phantom.A2A.Push`.
- New: `[:phantom, :plug, :request, :rejected]` telemetry for a request that `Phantom.Plug`
  refuses for its host, its origin or its size, or that `c:Phantom.Router.connect/2` answers
  with `:unauthorized` or `:forbidden`. It has the reason, the status and the origin that was
  refused, and never a token or another header. See `m:Phantom.Plug#module-rejected-requests`.
- New: the telemetry of a request, a task's state and an elicitation has `:mcp_session_id`, the
  `mcp-session-id` header of a client on `2026-07-28`. That version no longer has the header, so
  Phantom only records it: it isn't the `:session_id`, and it's never sent back.
- New: `[:phantom, :dispatch, :stop]` and `[:phantom, :dispatch, :exception]` telemetry have the
  `:principal` that `Phantom.Session.put_principal/2` set, and the `:error_message` that the
  client got. Nothing in that message is masked, so leave it out of what you store if a tool of
  yours can answer with something sensitive.
- Fix: a `Phantom.App` renders on Phoenix 1.6, and `runtime_phoenix` finds its routers there.
  Every app raised, with or without a layout.
- New: Phoenix is declared as an optional dependency, from version 1.6. An application without it
  doesn't get it.
- New: `Phantom.Session` has the `protocol_version` of a session negotiated with
  `initialize`.
- New: `redact: true` on a tool or event `field` shows `**redacted**` instead of
  its value in `inspect/1`, logs, `[:phantom, :dispatch]` telemetry `params`,
  validation errors and crash reports. Handlers receive the real value, and
  the schema clients see doesn't change. See the
  [Tools](guides/tools.md#redacting-sensitive-arguments) guide.
- Change: when a client calls a tool or an event type the router doesn't have,
  `[:phantom, :dispatch]` telemetry `params` and an inspected `Phantom.Request`
  show its arguments as `**redacted**`. So does the content of an elicitation's
  answer in a `tasks/update` request or a client's response.
- New: read what each read-only runtime tool reads from your own code, without
  an MCP session, such as `Phantom.Tools.Runtime.memory/2` for
  `runtime_memory`, with the same caps and deadlines. They don't authorize the
  caller. See `Phantom.Tools.Runtime`.
- New: `runtime_processes` takes `live_view`, to read only the processes that run a
  LiveView, and can rank by `total_heap_size`.
- New: `Phantom.Tools.Runtime.ets_table/2` reads one ETS table, with the processes that
  have it fixed. No runtime tool has it.
- New: the Runtime Dashboard, read-only LiveView pages for people, in a package
  of its own, `phantom_mcp_dashboard`. Your router must enforce who may open
  it. See the [Runtime Dashboard](guides/runtime_dashboard.md) guide.
- New: the Runtime Dashboard's Overview page shows the uptime and the counts against their
  limits, as `runtime_memory` does.
- New: `runtime_ports` lists sockets opened with Erlang's `socket` backend
  (`inet_backend: :socket`) or with `:socket`, which it left out without
  saying so. Every socket has its `state`, `type` and `module`, and
  `:max_collect` counts ports and sockets together. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_port`, a runtime tool that reads one port or socket in detail: its
  traffic, socket options, memory, OS process, links and monitors, and for a TLS
  connection its protocol, cipher and the subject of the peer's certificate. A stuck
  process gets a second to answer, and the row says when it didn't. `runtime_ports`
  has each socket's `socket` and each port's `registered_name`, to ask for one by. See
  the [Runtime Tools](guides/runtime_tools.md) guide.
- Security: `runtime_ports` shows only the program of a port that runs a command, with
  `…` for its arguments. They can hold a secret, and showed in the port's `name`.
- New: `runtime_process` shows a process's label, group leader, stack size,
  garbage collection, error handler and the processes it suspends, and
  `runtime_processes` shows labels. `runtime_supervisors` lists the processes
  linked to a worker that no supervisor started, with the type `linked`. See
  the [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_system`, a runtime tool that reports the OTP, Elixir, Phoenix
  and app versions, the system architecture, and every loaded application with
  its version, description and whether it's started. It returns environment
  variables only when you name them in the `:env_keys` option. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_os`, a runtime tool that reports the machine's CPU load and
  use, memory, swap and disks from Erlang's `os_mon`. It never starts
  `os_mon`: when it isn't running, a note says how to add it. In a container,
  CPU, memory and swap are usually the host's. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_metrics`, a runtime tool that summarizes the metrics your
  application defines with `Telemetry.Metrics`, by their tags, over the last 10
  minutes. It reads them from `Phantom.Tools.Runtime.MetricsBuffer`, which you
  add to your supervision tree. Name them in the `:metrics` option, such as
  `metrics: MyAppWeb.Telemetry`, and optionally LiveDashboard's
  `:metrics_history` callback for earlier measurements. Tags reach the model as
  they are. See the [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_db_stats`, a runtime tool that returns the statistics your
  database keeps, such as index use, table sizes, cache hits, bloat and locks,
  through `ecto_psql_extras`, `ecto_mysql_extras` or `ecto_sqlite3_extras`.
  When your application has none, a note says which to add. The SQL of
  statements is left out unless you set `sql_text: true`. It's mounted only
  when your application depends on Ecto SQL. MariaDB is untested. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_memory` reports the total bytes of I/O through ports and the
  CPU and I/O run queues, and with `allocators: true`, the allocated memory by
  allocator, with each one's maximum since the node started.
- Fix: `runtime_memory` left out of `allocated_bytes` and
  `allocator_used_bytes` the memory carriers that a scheduler gave up when
  most of their space was free, which hid most fragmentation.
- Fix: `runtime_errors` showed a process's label as it was, with any ID or
  email address in it. Labels now keep only their atoms and module names:
  `{:import_job, 42}` shows as `{:import_job, *}`.

## 0.10.0-rc.1 (2026-12-22)

- New: `config :phantom_mcp, :group` sets the options of the Group that Phantom
  starts, such as a longer `:replicated_anti_entropy_interval` so an idle
  application wakes less often. See the
  [Deployment](guides/deployment.md#persistent-streams) guide.
- New: `runtime_call_latency`, a runtime tool that traces one GenServer for a
  short window and reports each message's time waiting in the mailbox and
  handling it (p50, p95, max) by request, its callers, and how busy it was.
  It never reports the state or message contents. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_eval` recompiles changed code through the Phoenix endpoint's
  code reloader before it runs the code, and returns the compiler's output
  when it doesn't compile. Code that crashes a linked process or kills its
  own process now returns a tool error instead of crashing the request.
- New: `execute_sql` uses the first of the Phoenix app's `:ecto_repos` when
  neither the options nor the call name a repo, and its description says how
  to cast UUIDs.
- New: `get_source_location` takes `dep:name` for a dependency's folder.
- New: `get_logs` takes `regex`. `Phantom.Tools.Dev.LogBuffer` leaves out
  what Phantom logs and what the built-in tools log while they run.
- New: `Phantom.Session` has the `endpoint` that served the request, from
  `Phantom.Plug`. Runtime and dev tools take an `endpoint:` option.
- New: `runtime_errors`, a runtime tool that groups the errors your
  application logged by who failed and why (the exception module or exit
  class), with counts, first and last times, and the latest crash's
  stacktrace; never an exception's or a logged message. Add
  `Phantom.Tools.Runtime.ErrorBuffer` to your supervision tree to keep errors
  between calls; without it, the tool listens for `window_ms`. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: the `runtime_phoenix` runtime tool shows a Phoenix application's
  endpoints and their settings, routes an earlier route makes unreachable,
  LiveViews by view with their memory and growth and the assigns that hold the
  largest, channels by module, and PubSub subscribers by topic, with IDs and
  tokens in topics masked (`:mask_topic` takes your own function). It's mounted
  only when your application depends on Phoenix. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_db_pool`, a runtime tool for the connection pools of
  DBConnection, which Postgrex and Ecto use: each pool's connections as idle,
  in use and not connected yet, the processes holding one with their stacktrace, and
  the callers waiting for one, longest first, with how long each has waited.
  With `window_ms`, it says which holders kept their checkout throughout. It
  reads the pool without calling it, never the connections' state, and is
  safe to mount in production. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_telemetry`, a runtime tool that listens to your application's
  telemetry for a short window and reports how long Phoenix requests (by
  route), LiveView callbacks, channel messages, Ecto queries (by table, with
  the wait for a pool connection), Oban jobs and Finch and Req calls took:
  p50, p95 and max, slowest first. It never keeps params, SQL, job
  arguments or paths. See the [Runtime Tools](guides/runtime_tools.md) guide.
- New: `runtime_oban`, a runtime tool to find why Oban jobs are stuck,
  retrying, discarded or backed up: each queue's jobs by state, how long its
  oldest available job has waited and its producers; the jobs in each of
  those states with the exceptions they failed with; and the unfinished jobs
  a unique job can conflict with. It takes counts from Oban Met when that
  runs, never changes a job, and never returns args, meta or error messages.
  It's mounted only when your application depends on Oban. Ecto is a new
  optional dependency: an app that uses it needs 3.12 or later. See the
  [Runtime Tools](guides/runtime_tools.md) guide.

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
- New: Runtime tools. `mount_runtime_tools` in your router adds tools that let
  an agent inspect your running application: `runtime_memory`,
  `runtime_processes`, `runtime_process`, `runtime_ets`, `runtime_ports`,
  `runtime_supervisors`, `runtime_trace` and `runtime_eval`. All but
  `runtime_eval` are read-only and collect metadata only, on one node or
  several. `mount_dev_tools` adds `get_docs`, `get_source_location`,
  `get_logs` and `execute_sql` for development. See the
  [Runtime Tools](guides/runtime_tools.md) guide.
- New: `Phantom.Webhook.Client`, a behaviour for the HTTP client that
  `Phantom.Webhook` posts with. `Phantom.Webhook.Client.Mint` is the default
  and posts as `Phantom.Webhook.post/3` did. Set your own with
  `config :phantom_mcp, :webhook_client, MyApp.WebhookClient`.
- New, experimental: the Events extension (`io.modelcontextprotocol/events`)
  under MCP `2026-07-28`. Declare event types with `Phantom.Router.event/2`,
  read by a handler or published with `Phantom.Event.emit/3`, and clients
  receive them with `events/poll`, `events/stream`, or webhooks
  (`events/subscribe`). Webhooks are signed under Standard Webhooks, verified
  with a challenge before the first delivery, retried per event, and sent
  through `Phantom.Webhook`. Group delivers each subscription from one node
  and moves it to another node when that node stops or disappears.
  Subscriptions are kept in memory, or across restarts of the whole cluster
  with `Phantom.Event.Webhook.DETSStore` or your own
  `Phantom.Event.Webhook.Store`. `Phantom.Cache.add_event/2` and
  `remove_event/2` change event types at runtime, and `Phantom.Test` gains
  `list_events`, `poll_events`, `subscribe_events`, and
  `unsubscribe_events`. See the [Events](guides/events.md) guide.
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
  longer crashes the session with `FunctionClauseError` in
  `Phantom.Request.normalize_result/3`. Phantom sends nothing back for them,
  as JSON-RPC requires, and answers the other requests in the batch.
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
