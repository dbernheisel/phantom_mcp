# Runtime Dashboard

The [Runtime Tools](runtime_tools.md) let an agent look inside your running
application. The Runtime Dashboard shows people the same: Phoenix LiveView
pages, in a package of their own, `phantom_mcp_dashboard`, so that
`phantom_mcp` doesn't depend on LiveView. It doesn't need an MCP router.

The dashboard's own pages have no actions that change your application. Two options,
both off by default, allow more:

- `allow_destructive_actions: true` lets
  [pages you add](#livedashboard-pages) offer actions that change the running
  system. Anyone who can open such a page can then also kill any process, from
  LiveDashboard's details of a process.
- `tracing: true` lets people trace your nodes, which adds load while a trace runs.

An added page is your own code or a dependency's, so it can change something even
without the option.

## Installation

```elixir
def deps do
  [
    {:phantom_mcp_dashboard, "~> 0.1"}
  ]
end
```

Mount it in your Phoenix router:

```elixir
defmodule MyAppWeb.Router do
  use MyAppWeb, :router
  import Phantom.Dashboard.Router

  scope "/admin" do
    pipe_through [:browser, :require_staff]

    runtime_dashboard "/runtime", on_mount: {MyAppWeb.UserAuth, :require_staff}
  end
end
```

It serves its stylesheet and script under the same path, and runs on the
Phoenix and LiveView your application has. They work with a content security
policy of `default-src 'self'`. If yours takes nonces, name the assigns you
keep them in:

```elixir
runtime_dashboard "/runtime",
  csp_nonce_assign_key: %{style: :style_csp_nonce, script: :script_csp_nonce}
```

## Your router must enforce who may open it

> #### The dashboard has no login {: .error}
>
> Anyone who reaches its path sees the inside of your running nodes. Never
> mount it, in production above all, without a check of your own in front.

It skips everything that protects the runtime tools: your MCP router's
`c:Phantom.Router.connect/2`, the session's allowed tools, and the telemetry
an audit listens to. So check who's asking in two places:

- **In the pipeline**, such as `:require_staff` above. It guards the page load,
  the stylesheet and the script.
- **In `:on_mount`**, with a hook that checks the same. After the page loads,
  LiveView talks over a websocket that skips your pipeline, and connects again
  on its own after a deploy or a lost network. Without the hook, someone who
  signed out or lost their role keeps the dashboard for as long as the page
  stays open.

```elixir
defmodule MyAppWeb.UserAuth do
  import Phoenix.LiveView

  def on_mount(:require_staff, _params, session, socket) do
    case MyApp.Accounts.get_user_by_session_token(session["user_token"]) do
      {%{staff?: true}, _inserted_at} -> {:cont, socket}
      _ -> {:halt, redirect(socket, to: "/")}
    end
  end
end
```

A hook runs when the page connects, not while it stays connected. To end open
pages when someone signs out, disconnect their sockets, as
[LiveView's security guide](https://hexdocs.pm/phoenix_live_view/security-model.html#disconnecting-all-instances-of-a-live-user)
shows.

## Pages

| Page | Shows |
| --- | --- |
| Worth a look | What needs someone on any node, worst first, with a link to the page behind each. See [Worth a look](#worth-a-look) |
| Calls | The tools, prompts and resources that clients call, how often each fails and how long it takes, and the latest failures with their request and stack trace |
| Clients | Who connects, by name, version and protocol version, with their live sessions, how many calls they made and how often those fail |
| Registry | The tools, prompts and resources each MCP router has now, who added each, how often it was called and when last, and the names clients called that no router has |
| Tasks | The tasks that tools started, by the state a client was last told, and the questions waiting on a client or no longer waiting, with how each ended |
| A2A | What other agents ask of yours, how often each method fails and how long it takes, and whether the updates pushed to their webhooks arrive, with the latest that failed |
| Auth failures | The requests that were turned away, counted by reason, with the latest ones and the origins that were refused. Off until you turn it on |
| Session trace | The requests of one session, or with one trace ID, in order over all nodes, each with its trace and span ID, its request and how it was answered, as a table or a diagram |
| Overview | The uptime, memory by kind and its change over 5 seconds, the number of processes, ports, atoms and ETS tables against their limits, I/O, run queues, and on request the allocators |
| System | Every application loaded, with its processes, their memory and messages waiting, its version and whether it's started, OTP, Elixir, the architecture, and the environment variables you name. See [Processes by application](#processes-by-application) |
| OS | The machine's CPU, memory, swap and disks, from OTP's `os_mon` |
| Processes | The processes with the most messages waiting, memory, heap or reductions, and any one in detail, on every node side by side |
| Supervisors | One application's supervision tree on each node, with how many of its children run and restart. Each leads to its process |
| Tables | The largest ETS, DETS and Mnesia tables in one list, with the owners of the ETS ones, and any one of those in detail, never what's in them. See [DETS and Mnesia tables](#dets-and-mnesia-tables) and [One ETS table](#one-ets-table) |
| Ports | Ports and sockets, with their addresses and how many bytes wait to be sent, on request the bytes in and out per second, and any one in detail. See [Traffic](#traffic) and [One port](#one-port) |
| Errors | The errors logged, grouped by who failed, where and why |
| Call latency | How long one GenServer's messages wait and take to handle, how busy it is, and who's blocked on it, when you ask |
| Metrics | Your application's own `Telemetry.Metrics`, over the last 10 minutes |
| Trace | The calls to a module's functions, how long each takes (by function, in the order of the calls, or as a flame graph), who sends messages to a process, or what a process starts, links to and how it exits, when you ask |
| Phoenix | Channels and LiveViews with how many processes run each, and the endpoints. A LiveView links to its processes |
| DB pool | Each database connection pool as a box, with its connections checked out, idle or not connected, and the callers that wait for one outside it |
| DB stats | One of the statistics the database of an Ecto repo keeps at a time, such as cache hits, index use, table sizes or locks |
| Oban | Each queue with its available, executing and retryable jobs, how much of its limit it uses, and its oldest job's wait, never a job's args. With Oban Met, also its last ten minutes |
| Broadway | Each pipeline with its processes and messages waiting, and the stages of one with their options, as a table or a map, never a message. With a buffer, also what each stage handled and failed in the last 10 minutes, how long it took and how busy it was. See [Broadway](#broadway) |

A page reads when it opens, when you pick a node, when you [sort](#sort-a-table) it and when
you pick **Refresh**. It never refreshes on its own, and its header says when it was read.

Some pages need something in your application. While the node that serves the
dashboard doesn't have it, the page is dimmed in the sidebar and says what to
add when picked:

- **Auth failures** is off until you [turn it on](#auth-failures).
- **Trace** and **Call latency** are off until you [turn them on](#call-latency-and-trace).
- **OS** needs `os_mon`. Add it in `mix.exs`:

  ```elixir
  def application do
    [extra_applications: [:logger, :os_mon]]
  end
  ```

- **Metrics** needs the module that lists yours, and a buffer that keeps them. See
  [Metrics](#metrics).
- **DB pool** needs `DBConnection`, which `ecto_sql` brings.
- **DB stats** needs `ecto_psql_extras`, `ecto_mysql_extras` or
  `ecto_sqlite3_extras`, whichever is for your database.
- **Oban** needs `oban`. Add `oban_met` too for how many jobs finish and fail
  per minute, how long they run and wait, and the jobs available over the last
  ten minutes.
- **Broadway** needs `broadway`. Add a [buffer](#broadway) too for what each stage
  handles and fails, how long it takes and how busy it is.

**Errors** is never dimmed, but needs a `Phantom.Tools.Runtime.ErrorBuffer` in
your supervision tree, which keeps the latest 500 errors. Without one, the page
has only the errors logged in the second it listens for. It listens again when you sort, and
takes no other sort until then.

**Calls**, **Clients**, **Tasks** and **A2A** are never dimmed either, but need
[`:capture`](#call-history), which is off until you turn it on. **Registry** needs it only for how often each item was called.

### Sort a table

Pick a column's header to sort by it, from the smallest, the earliest or A. Pick it again for
the other way. An arrow marks the column and its direction, also when the page opens. Each
table of a page has its own sort:

| Page | Opens with | Sorts by |
| --- | --- | --- |
| Calls | The ones that fail most first, and the latest failures first | Every column |
| Clients | The ones that call most first | Every column |
| Tasks | The tasks that need someone first, the questions that wait longest first, and the ones that ended last first | Every column |
| A2A | The agent with the most requests first, the webhooks that lost most first, and the failed pushes tried last first | Every column |
| Auth failures | The reasons with the most requests first, and the latest requests first | Every column |
| Session trace | The latest 20, in the order they were received | Every column |
| Overview | The allocators with the most memory allocated first | Every column |
| System | The most memory first, or by application until the processes are counted | Every column |
| OS | The fullest disk first | Every column |
| Processes | The most messages waiting first | Messages waiting, memory, heap and reductions |
| Supervisors | The children in their supervisor's own order | Every column |
| Tables | The largest first | Every column but the nodes with a copy |
| Ports | The most bytes waiting first | Every column |
| Registry | By router, and then by name | Every column |
| Errors | The latest first | Every column |
| Call latency | The calls that took the most time in all first, then the other messages, and the callers blocked for the longest in all first | Every column |
| Metrics | In the order your application lists them | Every column |
| Trace | The functions that took the most time first, or those with the slowest p95, the senders of the most messages first, or what a process did in its order | Every column |
| Phoenix | The most processes first | Every column of channels and LiveViews |
| DB stats | In the order the database returned them | Every column |
| Oban | The most available jobs first | Every column |
| Broadway | The pipelines that fail most first, or without a buffer those with the most messages waiting, and the stages in the order messages go through them | Every column |

The page sorts all the rows before it cuts them, so the ones it shows are the first of all
of them. A row without a value in the column, such as a port without a peer, is last in both
directions. IP addresses and the numbers in a client's version sort as numbers. On Calls,
one that only asked questions counts as 0% in **Failed**.

Some tables open in an order that no column has: A2A's requests, Supervisors, Metrics, Call
latency's messages, what a process did on Trace, a pipeline's stages on Broadway, and many
statistics on DB stats. A line above
them says so. To get that order back after you sort them, open the page again, or on DB stats
pick another statistic. By **State**, tasks go from stuck to
cancelled, and not from A to Z. By **Received**, Session trace has the latest 20 in both
directions.

**Refresh** and another node keep the sort. **Node** is a column only while all nodes show,
except on Auth failures, which always has it. With one node picked, a page without that
column that was sorted by it has the order it opens with. So does Registry
sorted by **Router** when there is only one.

- On **Supervisors**, a sort keeps the tree: it sorts the children below each supervisor.
- On **System**, **OS** and **Overview**, all nodes have one sort, with a table for each.
- **Metrics** and **DB stats** sort amounts by value and not by their text, so 900 kB comes
  before 1.2 MB. On Metrics, sizes come before durations, and both before other units.
- On **Oban**, **Limit used** sorts by the share, and **Available, 10 min** by the most there
  were in one of those minutes.
- On **Broadway**, **Busiest stage** sorts by how busy that stage is.
- A table of one row has nothing to pick on Overview, System, OS, Supervisors, Call latency,
  Metrics, Trace, Phoenix, DB stats, Oban and Broadway. On the other pages its headers can still be picked.
- With all nodes picked, Metrics, Trace, Phoenix, DB stats, Oban and Broadway show the first 100 of all
  nodes together, and not of each. Call latency has its own tables for each node.
- **DB pool** has no table to sort, and neither has **Worth a look**, which has the worst first.

Metrics, Call latency, Trace, Phoenix, DB stats, Oban and Broadway read up to 5,000 rows and show the
first 100 of them. When there are more than 5,000, the page says that a sort leaves out the
rest. Supervisors sorts the children it read, 1,000 on each node.

## Processes by application

**System** counts the processes of each application when it opens, apart from the list of
applications, which shows first. Pick **Recount processes** to count again without reading the
rest. The header says when they were counted.

- An application that runs no processes, like most libraries, says **none**. It's last when you
  sort by a count, in both directions.
- **No application** has the processes that belong to none, such as those Erlang starts before
  any application, so that the rows add up to all of the node's processes.
- **Messages waiting** is the sum for all of an application's processes. Processes shows which of
  them has the most.
- When the count fails or times out, the page says so and still lists the applications.

A count looks at every process of the node, as Processes does when it opens. On one laptop that
took about 35 ms for 10,000 processes and 0.4 s for 100,000, and the node used about 20 MB and up
to 140 MB more memory meanwhile. It stops at 100,000 processes, or your `:max_collect` in
[`:runtime_opts`](#options-for-reading), and says so. An application then has a dash and not
**none** when none of its processes were among them.

## Worth a look

The dashboard opens on what it found by these rules, on every connected node.
They're fixed, with no settings:

| When | It says |
| --- | --- |
| A node doesn't answer | Act now |
| A process has 1,000 or more messages waiting | Act now |
| A process has 100 to 999 messages waiting | Soon |
| Atoms, processes, ports or ETS tables reach 95% of their limit | Act now |
| They reach 80% | Soon |
| A supervised process is restarting when the page is read | Soon |
| Anyone is waiting for a database connection | Soon |
| More processes wait for a CPU than twice the node's CPUs | Soon |
| A node uses more than twice the memory of the next highest | To know |
| An error was logged since the node began keeping them | To know |

Below them it says what was checked and found fine, and what it couldn't check:

- The CPU rule needs `os_mon` on the node, for its number of CPUs. In a container
  that's usually the host's.
- The database rule needs `DBConnection` and a pool.
- The error rule needs a `Phantom.Tools.Runtime.ErrorBuffer` on the node. Unlike
  the Errors page, this one never listens for errors.
- The memory rule compares nodes, so it needs two that answer. With one node picked,
  it still compares that one with the others.

A node that has left the cluster isn't a finding, since no node lists it any more.
On each node, the page lists the 100 busiest processes and the latest 100 kinds of
errors at most, and looks for restarts among the first 1,000 supervised processes.
It says so when there are more.

The sidebar has the number of findings on all nodes, whichever is picked. It's from
the last time you opened or refreshed Worth a look, so it isn't there until you have.
LiveDashboard pages don't show it.

## Calls

Calls has a row for each tool, prompt and resource template that was called, the
ones that fail most first, 100 at a time. A call fails in one of three ways:

- **Protocol**: Phantom answered with a JSON-RPC error, such as for arguments that
  don't match the tool's schema.
- **Tool**: the tool answered with an error, which has `isError`.
- **Exception**: the handler raised, threw or exited.

**Failed** is the share of answered calls that failed, in red from 10%. A call that
asked the client a question instead of answering is counted under **Calls**, but it's
neither failed nor answered, so it isn't part of that share. Its row says "Asked the
client a question". A cancelled call counts as one that didn't fail.

p50 is the duration that half of the calls took at most, and p95 and p99 are the same
for 95% and 99% of them. p95 needs 20 calls and p99 needs 100, so that one slow call
doesn't look like a trend.

Pick a recent failure to see its client, the end of its session's ID, its trace ID, its
request, and an exception's stack trace:

- The request has `**redacted**` in place of the values of fields declared with
  `redact: true`, and leaves out `_meta`. A resource's has its template, not the URI.
  A request over 10 KB is cut short.
- An exception has its module and stack trace, never its text, which can quote what
  the client sent.
- The text of another error shows once you [record it](#call-history).
- The trace ID says where it's from. Phantom makes one only when the client sent none
  and no OpenTelemetry span was current, and your tracing tool doesn't know that one.
- Pick the session or the trace ID to see the calls around it in
  [Session trace](#session-trace).

With calls of several callers, pick a **Caller** to count only theirs, and **Show these in
order** to see them in [Session trace](#session-trace). A caller is the principal that your
router sets with `Phantom.Session.put_principal/2`, and the name of the client. So two windows
of one application that the same person uses are one caller. Without a principal, it's all who
use that client.

The page counts what the history still has. At the end it says how far back that goes
on each node, and whether the history is full. Other traffic, such as A2A requests,
shares the history's bound, so a lot of it can push calls out.

## Clients

Clients has a row for each name, version and protocol version, the ones that call most
first, 100 at a time, with the calls of each protocol version below. **Failed** is the same
share as on Calls. A client names itself, so a name isn't proof of who called.

**Live sessions** counts the sessions that Phantom still answers: those that their client
hasn't ended, and that had a request in the last 24 hours. With one node picked, it counts
those that have their stream on that node, or that have no stream and made calls there.
A client on protocol `2026-07-28` keeps no session.

The live sessions are the ones Phantom knows now. The calls are from the
[call history](#call-history), and count what it still has.

## Registry

Registry lists what each MCP router has when the page is read, from `Phantom.Cache`: its
tools, its prompts, and its resources by their URI template. A session that may use only
some of them sees fewer.

- **Added by** is the router for what's declared in it, and the running app for what was
  added later, such as with `Phantom.Cache.add_tool/2`.
- **Nodes** shows with **All nodes** picked. `Phantom.Cache` changes one node at a time, so
  a tool can be missing on some.
- **Calls** and **Last called** are from the [call history](#call-history), and count what
  it still has. It doesn't have a call's router, so a name that two routers have shows the
  calls of both.

Pick a column's header to [sort](#sort-a-table) by it, over all routers. **Router** is a
column when there are several. **Nodes** sorts by how many nodes have an item.

**Called, but not here** has the names that clients called and no router has now, the 20
called last. It sorts on its own, before it's cut to 20. Each was removed, or a client has
it wrong. A resource that no template matches has only its scheme, such as `myapp://`.

Most routers load on their first request, on each node. Until one has, the page says so and
shows no tables. Once one has, calls to a router that hasn't yet, which a history kept in a
file can have after a restart, are under **Called, but not here**.

## Tasks

Tasks lists the [tasks](tasks.md) that tools started, and the [questions](elicitation.md) they
ask clients. All of it is from the [call history](#call-history).

Your application stores its tasks, and Phantom doesn't. So a task's state is the one that
Phantom last sent to a client: in the tool's answer, when the client asked with `tasks/get`, or
in a notification. If your application finishes a task and no client is told, the page still
has the state before.

- **Stuck** is a task that's still working, with no change for 10 minutes. Phantom has no such
  state: the page works it out. **Last asked about** says whether its client is still polling.
  When nodes sent different states, or a client polled for hours, it can show some minutes late.
- A client that cancels a task is told the new state only when it asks again, so until then the
  page has the old one.
- **Tool** and **Started** are missing for a task that started before the history did.
- A task's ID gives access to it, so the page shows only its first 8 characters.

**Waiting on a client** has the questions that a handler is waiting for: the message as the
handler wrote it, the names of a form's fields or the host of a page to open, the tool and
request that asked, the client with its protocol version, since when it waits and when it gives
up. **No longer waiting** says when and how the others ended: answered, declined, cancelled,
with an error from the client, or timed out. One has **Lapsed** when its time ran out and
nothing says how it ended, such as when its node restarted or its call was cancelled.

The page can't show:

- A client's answer. It's never stored.
- A question that a handler asks with `state:`, without waiting for the answer. Its call on
  Calls says "Asked the client a question".
- That a client gave up before the time ran out. Until then the question is waiting.

The page opens on all nodes, since a client on protocol `2026-07-28` can ask any of them about a
task. With one node picked, it has only what that node sent, and another may have sent a newer
state.

## A2A

A2A shows the traffic of your [A2A agents](a2a.md), from the [call history](#call-history).

**Requests** has each agent and method that other agents asked for. One failed when it was
answered with a protocol error, or raised. It counts neither a task that your agent answers as
failed nor an error after a stream started, and a request turned away before it reached an
agent, such as one without authorization, isn't here or under Auth failures. A streamed request takes as long as its
stream stays open. Without requests, the page names your routers when none of them has an
agent. It finds the ones that are loaded: all of them in a release, and in development those
that were used.

**Pushes, by webhook** counts the updates about tasks that Phantom sent to clients' webhooks:

- **Lost**: the ones it gave up on and the ones it dropped, together.
- **Gave up**: every try failed, or the first one did in a way that isn't retried, such as with
  a 404. See `Phantom.A2A.Push` for when it retries.
- **Dropped**: Phantom never tried, mostly because 100 updates of the same task were already
  waiting for that webhook.
- An update that may be tried again is only in **Updates**. Updates that wait when a node stops
  are lost, and nothing records that.

**Recent failed pushes** has each update with a failed try: when it was last tried, what the
webhook answered to the last try that failed, and whether Phantom gave up, delivered it on a
later try, or may try again.

If your agent delivers its pushes itself with `Phantom.A2A.Push.deliver/3`, give that
`:attempt` and `:retries_left`. Without `:attempt`, each try counts as an update of its own.
A job can be tried again on another node: pick all nodes to see its tries as one update.

What a message or an update says is never stored. A webhook shows as its host only, since the
rest of its URL can hold a secret, and a task's ID as its first 8 characters, since the whole
one can give access to the task.

## Auth failures

Auth failures shows the requests that Phantom turned away before they reached a tool. That
says who was turned away, so it's off, and nothing is recorded for it, until you turn it on
beside [`:capture`](#call-history):

```elixir
config :phantom_mcp_dashboard, :history, capture: true, auth_failures: true
```

Everyone who can open the dashboard can then open this page too.

| Reason | Answer | Decided by |
| --- | --- | --- |
| Origin not allowed | 403 | Phantom, from `:origins` |
| Host not allowed | 403 | Phantom, from `:hosts` |
| Request too large | 413 | Phantom, from `:max_request_size` |
| Not signed in, or token refused | 401 | Your router's `c:Phantom.Router.connect/2` |
| Forbidden | 403 | Your router's `c:Phantom.Router.connect/2` |
| Too many requests | As you say | Your rate limiter, [when it reports them](#your-own-refusals) |

A client that signs in with OAuth is told how by a 401, so some of those are no failure.

**Recent** has each request's reason, its node, and:

- **Origin**: the one that was refused, so you can see which site to allow. It's what the
  client sent, which isn't proof of where it came from. For another reason it's a dash, also
  when the request had an origin.
- **Path**: where your router forwards to `Phantom.Plug`, such as `/mcp`. The rest of a
  request's path is left out, with `…` in place of a param, since it can hold a token. It's a
  dash when nothing forwards to the plug.

A token, or a header other than a refused origin, is never in the event, the history or the
page.

Each node keeps as many of these as its history keeps calls, apart from them, so a client that's
refused over and over pushes out older refusals and never a call.

These aren't here:

- A request that `connect/2` answers with `{:not_found, _}` or `{:error, _}`, or that isn't a
  valid MCP request.
- One that's refused before it reaches Phantom, such as by your own plugs, or by `Plug.Parsers`
  for a body over its `:length`.
- One that `Phantom.A2A.Plug` refuses.

### Your own refusals

Phantom has no rate limiter. To have the requests that yours refuses on this page, emit
Phantom's event from it:

```elixir
:telemetry.execute(
  [:phantom, :plug, :request, :rejected],
  %{system_time: System.system_time()},
  %{
    kind: :auth_failure,
    reason: :rate_limited,
    status: 429,
    router: MyApp.MCP.Router,
    path: "/mcp",
    origin: nil
  }
)
```

The `:reason` must be an atom. A request with any other isn't recorded, and logs an error. One
of your own, such as `:banned`, shows as it is, decided by your application. Give the `:path`
as text of your own and not the request's, which can hold a token. The history keeps only the
reason, the status and the path, whatever else you add. Your own handlers can listen for this
event too: see `m:Phantom.Plug#module-rejected-requests`.

## Session trace

Session trace takes one of these, and shows its latest 20 requests, in the order they were
received. **Show earlier calls** has the 20 before those. [Sort them](#sort-a-table) by another
column, such as **Took**, for the first 20 of all of them, and **Show the next calls** for more:

- **A session's ID**, or its last 8 characters, as Calls and Tasks show it. Whoever
  has a whole one can act as that client, so the page shows only its end. When several
  sessions' IDs end the same, it asks for a whole one.
- **A trace ID**, for the requests that have it.

A link from Calls shows those of one [caller](#calls). Its address has a hash of the caller, not
the principal.

The session's ID is the `mcp-session-id` header. Protocol `2026-07-28` no longer has it, but when
a client sends it all the same, its requests are found by it. Phantom only records that one.
Without it, their [caller](#calls) or a trace ID ties those requests together.

A client can choose a session ID that looks like a trace's. An ID that's both is taken as the
session's, with a button for the trace. What you enter isn't in the page's address, so a reload
asks for it again. A link from another page has only the end of an ID.

Where a trace's or a span's ID is a session's too, Calls and Session trace show only its end.
They know the sessions that are live or in the history, on the nodes that answer within a
second.

Each request has its outcome, how long it took, the node that answered it, and the start of its
trace ID and span ID, which find the same call in your tracing tool. Phantom makes a trace ID
only when the client sent none and no OpenTelemetry span was current. The page marks those
**by Phantom**: your tracing tool doesn't know them. A call that asked the client a question
says so, and isn't a failure. The client answers in a later call.

Pick a request to see its whole IDs, what was sent, masked as on Calls, and how it was answered:
the outcome and size of a response, never its text, since `redact: true` marks what a client
sends and nothing marks what a tool answers. Only the text of an error can be
[recorded](#call-history). Requests other than tool, prompt and resource
calls, such as `tools/list`, are stored without their params.

**Diagram** draws the ones shown, in the order they were received, from the client to each
node, with a red cross for a failed one.

The requests are from the [call history](#call-history), so a session without any there isn't
found, even while its client is connected.

The page opens on all nodes, since any of them can take a session's requests. Their order is by
each node's own clock, so two that are milliseconds apart on different nodes can be swapped.

## Processes

Pick a process to see it in detail. One with a registered name has a column for
each node, with its health there on top: 100 messages waiting is a warning, and
1,000 needs you now. Pick a column to see what's around the process on that
node. A pid means something on its own node only, so a process without a name
has one column.

From there you can open its group leader, its supervisor, and each process that it's
linked to, that it monitors, or that monitors it. The map draws each of the first 250 of each
kind as a box, which is a link too, and the list under it has them by name. Both say how many
more there are. A process that's linked, as a supervisor and its children are, is a square box
with a solid line in color. One that only monitors the other, or is monitored, is a pill with a
dashed line: a crash of one doesn't take the other with it. Zoom in on the map when it has many. A linked port opens on
[Ports](#one-port).

- A process with a registered name opens by that name, with a column for each node.
- One without a name opens by its pid, on its own node.
- One on another node says which, and opens there. When it can't be read, such as on a node
  without `phantom_mcp`, it's text and not a link.
- One that has exited since the page was read says that it isn't running.

Your browser's Back returns to the process you came from. **All processes** keeps the node
and the order you picked.

The list opens with the most messages waiting first. [Sort it](#sort-a-table) by **Messages
waiting**, **Memory**, **Heap (words)** or **Reductions**.

The list has the first 100 processes. To find another, enter a part of its label, registered
name or initial call in **Name contains**, in uppercase or lowercase. The node looks at all its
processes, not only at those listed. The table doesn't show an initial call, so a process found
by it can have only a pid there. The page's address has what you entered, and it stays when you
pick another node, sort the table or open the map. To list every process again, empty the box or
pick **All processes**.

On the Phoenix page, pick a LiveView to list only the processes that run it, on
that row's node. You can sort them, draw their map and pick another node, and
**All processes** lists every process again. A channel has no link.

A process with a label, set with `Process.set_label/1`, shows the label first, with its
registered name or pid in parentheses, such as `{:import_job, 42} (MyApp.Importer)`. It has the
same name on Worth a look, Tables and Ports, and as a caller on Call latency. On Supervisors, a
child's ID is in the parentheses when it has one.

The page never shows a process's state or messages. It shows a label as it is, so everyone who
can open the dashboard sees the IDs in it, such as a channel's topic. Don't put a secret in a
label. Only the ID in the label of a Phoenix socket is masked, since `phx.gen.auth` puts the
session token in it.

Processes and Supervisors each have a **Map** beside the table. On Processes,
it draws the 5 with the most of the column you sorted by, in either direction, and who
monitors them. The table opens sorted by **Messages waiting**, so the map is empty when no
process has messages waiting. To fill it, sort the table by **Memory**, **Heap (words)** or
**Reductions**. On Supervisors, it draws the tree, with a number in place of the children
where a supervisor has more than 10. The dashboard serves the script that draws them, [Pele](https://pele.run),
itself, and loads it with the first map or diagram you open.

## DETS and Mnesia tables

**Tables** lists every kind of table together, with its **Kind**:

| Kind | Shows |
| --- | --- |
| ETS | Who owns it, its type, how many objects it has and its memory |
| DETS | Its type, how many objects it has and the size of its file. Only those open on the node are listed |
| Mnesia | Where it's kept, its type, how many objects it has, its memory, and every node with a copy. For one kept on disk only, it's the size of its file |

The page has the largest 100. Sort by **Kind** to bring the DETS or Mnesia tables
together, however small. Mnesia keeps its tables in ETS and DETS, but each is listed once,
as Mnesia's. One that's in memory opens as an ETS table does.

A table that doesn't answer within half a second, a tenth of the runtime's `:timeout`, is
first in the list, with an error. So is one whose file fails while it's read, but only that
once: DETS doesn't report it to later reads. Where Mnesia isn't in the release or doesn't
run, a note below the list says so. The page never starts it.

## One ETS table

Pick an ETS table on **Tables**, or a Mnesia table in memory, to open it on its own node. The page shows its name, ID, type,
protection, size and memory, and the processes around it, which lead to their page on
**Processes**:

| Row | Shows |
| --- | --- |
| Owner | The process that the table is deleted with, unless it has an heir |
| Heir | The process that gets the table when its owner exits |
| Fixed by | The processes that have it fixed with `:ets.safe_fixtable/2`, such as while they go through it |
| Linked to its owner | The processes whose crash can take the owner, and the table, with them |

A named table has a column for each node, as a process with a registered name has.

## Traffic

Pick **Measure traffic** on **Ports** to see how many bytes each port and socket gets and
sends per second, in **In/s** and **Out/s**, with the most in first. It measures for 1 second,
or less with `:max_window_ms` in `:runtime_opts`, and again each time you sort, pick a node or
pick **Refresh**, until you pick **Stop measuring**. A port that opens or closes in that
second isn't in the list. With a `:max_window_ms` of 0, the page has no such button.

A connection that sends static files or downloads over HTTP without TLS can look almost idle:
Erlang doesn't count the bytes of a file sent with `:file.sendfile/2` from a socket of its
default backend.

## One port

Pick a port or a socket on **Ports** to open it on its own node. The page shows the
groups that apply to it:

| Group | Shows |
| --- | --- |
| Traffic | The bytes and packets received and sent, the largest and average packet each way, and the bytes that wait to be sent |
| Socket options | The buffers, active mode, no delay, keepalive and packet |
| Port | Its ID, registered name, memory, OS process, links and monitors |
| TLS | The protocol, the cipher, and who the peer's certificate is for |

Its owner and its links lead to their page on **Processes**. A port with a registered
name has a column for each node, as a process with one has.

A stuck process can't stop the page from opening. The owner of a TLS connection, and the
process that holds a socket of Erlang's `socket` backend, get a second to answer, or half of
the `:timeout` in `:runtime_opts` when that's less. After that, their group says that the
owner didn't answer.

The page never shows what a port sends or receives, or a key. Of a certificate it shows only
the `CN`, `O`, `OU`, `L`, `ST` and `C` of the subject, as they are: a `CN` that is an email
address shows. Of a command it shows only the program, with `…` for the arguments. A
program whose path has a space in it is cut there too, unless the port runs it by its full
path with `:spawn_executable`.

## Metrics

Metrics shows the last 10 minutes, from a `Phantom.Tools.Runtime.MetricsBuffer` in
your supervision tree:

```elixir
children = [
  # ...
  {Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry}
]
```

Without one, the page is dimmed. When only another node has none, the page says so
when you pick that node.

If you gave the buffer a `:name`, pass it as `:metrics_buffer` in `:runtime_opts`. A
buffer that keeps other metrics than the page's isn't read, and the page says so.

Metrics takes the list that you give LiveDashboard or a reporter. Name the same
module as the buffer's, whose `metrics/0` it calls, or `{module, function}`:

```elixir
runtime_dashboard "/runtime",
  runtime_opts: [metrics: MyAppWeb.Telemetry]
```

Each metric shows the values of its kind: a sum, a last value, or a mean and
p95. If your application keeps their history for LiveDashboard, pass the same
`:metrics_history` to have it summed up too.

Metrics shows your tags as they are. When one can hold something sensitive,
such as an email address, leave it out of the metric or mask it in
`:tag_values`.

## Call latency and Trace

These two trace a running node, which costs it some work, so nothing starts
until you pick the page's button. Opening the page, **Refresh** and picking a
node only check whether a trace is running. A trace takes 5 seconds, or less
with `:max_window_ms`, and stops early after `:max_events` events. A node runs
one at a time, whoever starts it, an agent's `runtime_trace` included.

They're off by default. Turn them on if everyone who may open the dashboard may
trace your nodes:

```elixir
runtime_dashboard "/runtime", tracing: true
```

- **Call latency** takes a GenServer, by its registered name or pid. It times
  each kind of message: how long it waited in the mailbox and how long the
  callback took.
- **Trace** takes a module, to count the calls to each of its functions and
  their total time, or a process.

Pick **How long a module's calls take** on Trace for the p50, p95 and max of
each function. Every call costs the node a message, so the trace first counts
the calls for 0.1 seconds, and doesn't start above 100,000 a second. Name a
process then, to time the calls of that one alone. **Not finished** counts the
calls that hadn't returned when the trace ended, and those whose end the trace
can't tell. See
[`runtime_trace`](runtime_tools.md) for what the times mean and how the node is
protected.

The buttons beside the heading show the same trace in two more ways. A call has a
time there only if the table counts it as finished:

- **Call sequence** has the calls in order, each below its caller, with when it
  started, how long it took, and a bar of when it ran within the outermost call
  around it. It shows the first 100.
- **Flame graph** has a bar for each function, below the one that called it, as
  wide as the time of its calls. A function with two callers has two bars. Calls
  that didn't finish have a dashed bar of their own, only as wide as the calls
  below it. It draws the 100 widest, and says how many calls have no bar, since
  they didn't finish or are too short to draw.

`:max_rows` changes both numbers. Know what the two leave out:

- They have the functions of the module alone. Time in other functions counts for
  the function that called them, and a call that went out through another module
  and came back is below the function it went out from. A process has its own
  calls: one that a GenServer handles isn't below the one that waits for it.
- When the trace can't tell the end of a call, the next ones can be below a caller
  further up, or below none.
- Some callers can be wrong where some times can be: in a function that calls
  itself in a loop, or more than once on one line. A call can then have a shorter
  time than the calls below it, and its bar is as wide as those.

With all nodes picked, each traces on its own. A pid means something on its own
node only, so pick that node, or use a name.

Neither shows a message, an argument or a state: of a message you see its kind,
such as `call :charge`.

## Database and Oban

DB stats asks one Ecto repo at a time, and its header says which. **Repo** lists
those that run on the node picked, and the page opens on the first by name. To
offer only some, name one or a list in `:repo`. The page then opens on the first
of those that runs, and can't ask another. Oban reads the instance named `Oban`,
or the one in `:oban`:

```elixir
runtime_dashboard "/runtime",
  runtime_opts: [repo: [MyApp.Repo, MyApp.AnalyticsRepo], oban: MyApp.Oban]
```

Each time DB stats reads, it takes one connection of that repo's pool for a
short while, and none of another's. The statistic stays when you pick another
repo or node. When the repo's database doesn't have it, the page says so and
names those it has.

With all nodes picked, **Repo** lists the repos of every node, and the page says
which nodes don't run the one picked. A repo started under another name than its
module's isn't listed.

DB stats leaves out the SQL of statements, which can hold any value your
application puts in a query, such as an email address or a token. If everyone
who can open the dashboard may see those, show it with `sql_text: true`. To
highlight it too, add [Lumis](https://lumis.sh) and its SQL parser in `mix.exs`:

```elixir
{:lumis, "~> 0.10"},
{:lumis_wasm_sql, "~> 0.26.0"}
```

Nodes that share a database return the same statistics and jobs, so with all of
them picked, each is listed once for each node.

## Broadway

The page lists the [Broadway](https://hexdocs.pm/broadway) pipelines on the node
picked. Pick one to see its stages: its producers, its processors, and each batcher
with its batch processors. It needs neither `broadway_dashboard` nor
`phoenix_live_dashboard`.

Broadway doesn't count what a pipeline does. To see that, add a buffer to your
supervision tree, before your pipelines:

```elixir
children = [
  # ...
  Phantom.Tools.Runtime.BroadwayBuffer,
  MyApp.Pipeline
]
```

It counts the last 10 minutes of the pipelines on its own node, or since it started, so
each node needs one. If yours has another name, give it as `:broadway_buffer` in
`:runtime_opts`.

- **Failed/min** counts a message that raised or that your code marked as failed. The
  ones a batch processor failed count for the pipeline too.
- **p95 time** is for one message in the processors, and for one batch in the batch
  processors.
- **Busy** is the share of their time that a stage's processes worked. Give a stage near
  100% a higher `:concurrency`, or make its work shorter. Work counts when it ends, so a
  stage in its first long batch shows 0%.
- **Processes** says **3 of 5** while some of a stage's processes don't run.

Producers have no such figures, because Broadway has no telemetry for them. The page
changes nothing, and never shows a message, its data or its metadata, or the options of a
producer's module.

## Nodes

Each page opens on the node that serves it, except Worth a look, Tasks and Session trace,
which open on all of them. Pick another connected node, or all of them, in its header.
Supervisors has a tab for each node instead, and a process or a port with a
registered name has a column for each. The dashboard keeps the node picked from page to page, in the address. A
node that doesn't answer in time is named on the page, beside what the others
returned. A node must run `phantom_mcp` to be read, and `phantom_mcp_dashboard`
too for Calls, Clients, Registry, Tasks, A2A, Auth failures and Session trace.

## LiveDashboard pages

A page made for [LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard), a
module that uses `Phoenix.LiveDashboard.PageBuilder`, can sit beside the
dashboard's own. List it as you do for `live_dashboard`:

```elixir
runtime_dashboard "/runtime",
  additional_pages: [checkouts: MyAppWeb.CheckoutsPage]
```

Your application must depend on `phoenix_live_dashboard`, 0.8.5 or later,
though its router doesn't have to mount it:

```elixir
{:phoenix_live_dashboard, "~> 0.8.5"}
```

The page runs as it does in LiveDashboard and keeps its look, which is for light
screens only. A few things differ:

- It refreshes only when you pick **Refresh**.
- It shows one node at a time. As LiveDashboard does, it loads LiveDashboard's
  `Phoenix.LiveDashboard.SystemInfo` module on a node that doesn't have it.
- Hooks that the page adds to LiveDashboard's JavaScript work, registered from
  the `:on_mount` of `runtime_dashboard`.

A page that can change something offers to only with `allow_destructive_actions: true`, as in
`live_dashboard`. LiveDashboard's own details of a process then offer to kill it too. It's off by
default. It only tells the page what to offer: a page can still act without it, so your router's
checks are what decide who may.

```elixir
runtime_dashboard "/runtime",
  allow_destructive_actions: true,
  additional_pages: [checkouts: MyAppWeb.CheckoutsPage]
```

The page's options and what its `init/1` returns are kept in the page's signed
session, which its viewer can decode, so never put a secret in them.
LiveDashboard's stylesheet has its font and icons inside it, so a content
security policy must allow `data:` in `font-src` and `img-src` to show them.

## Options for reading

The pages read with the defaults of `Phantom.Tools.Runtime`, except that
Supervisors and Worth a look read up to 1,000 rows and 500 KB from each node, and
those that [sort what they read](#sort-a-table) up to 5,000 rows and 5 MB. Of
those, `:max_rows` says how many show, and `:max_bytes` applies to Overview, System and OS only.
Change them with `:runtime_opts`, such as to wait less for each node, or to name
the environment variables that System shows:

```elixir
runtime_dashboard "/runtime",
  runtime_opts: [timeout: 2_000, env_keys: ["RELEASE_NAME", "PHX_HOST"]]
```

System shows the variables' values as they are, so never name a secret.

One process is read up to 1 MB, whatever `:max_bytes` says. A process with more
links and monitors than that, some 50,000, shows as too large.

## Call history

The dashboard keeps a bounded history of MCP calls on each node that runs
`phantom_mcp_dashboard`, in the store you configure:

| Store | Keeps entries | After a restart |
|---|---|---|
| `Phantom.Dashboard.History.ETSStore` (default) | In memory | Lost |
| `Phantom.Dashboard.History.DETSStore` | In memory and in a file | Loaded from the file |

The Calls, Clients, Registry, Tasks, A2A, Auth failures and Session trace pages show
it. Recording is off until you turn on `:capture`:

```elixir
config :phantom_mcp_dashboard, :history,
  capture: true,
  store: Phantom.Dashboard.History.DETSStore,
  path: "/var/lib/my_app/history.dets",
  max_entries: 5_000
```

This is read when the `phantom_mcp_dashboard` application starts. When it can't
open the file, it doesn't start, which stops a release from booting. Put the
file on a disk that outlives a deploy, such as a mounted volume. Calls never
wait for the file: the store saves to it every few seconds and when it stops, so
a node that is killed loses its last few seconds of history.

Keep the file in a folder that only your application's user can enter. The store
creates a missing folder that way (mode `0700`). It never changes a folder that
exists, and logs a warning when it starts if other users have access to it: they
may read the file while it's created or repaired.

With `:capture`, each `tools/call`, `prompts/get` and `resources/read` is an entry
with its duration, outcome, client, principal, arguments, trace ID and span ID. The states of
tasks, elicitations, A2A requests and A2A pushes are recorded too. The values of
fields declared with `redact: true`, the parameters in a resource's URI, a client's
answers to elicitations and the text of exceptions are never stored, but other
arguments are, so protect the history as you do your logs. The docs of
`Phantom.Dashboard.History` list all it stores.

A client's other requests, such as `tools/list`, are kept apart, without their params. A client
can poll a task every few seconds, so they have a limit of their own and never push out a call.
The history also has one record for each task, with the last 30 states that were sent and when. Of
many polls that were told the same, it keeps only some.

The text of an error that a client got, from a tool or from Phantom, is recorded only with
`error_messages: true` beside `capture: true`, up to 10 KB. Nothing in it is masked, so check
what your tools answer with first. An exception's text is never stored.

The requests that Phantom turned away are recorded only with
[`:auth_failures`](#auth-failures) too.

Past `:max_entries`, 1,000 by default, each new entry drops the oldest one, in
memory and in the file. As many other requests, tasks, elicitations and requests turned away
are kept beside the calls. The bound counts entries, not bytes.

The history is per node: each node keeps the calls it handled, nothing is shared
between nodes, and each node needs its own file. Read another node's history
with `:erpc.call(node, Phantom.Dashboard.History, :list, [])`.

`Phantom.Dashboard.History.list/1` and `Phantom.Dashboard.History.counts/1`
filter by method, name, session, trace, client, principal, task and time.
`Phantom.Dashboard.History.elicitations/1` lists the questions that wait for a
client's answer, and how the others ended, `Phantom.Dashboard.History.tasks/0`
the tasks, `Phantom.Dashboard.History.list(kind: :request)` the other requests, and
`Phantom.Dashboard.History.list(kind: :auth_failure)` those turned away. For another store, implement `Phantom.Dashboard.History.Store`.

## A page in your own LiveView

Each page is a LiveComponent that works without the rest of the dashboard:

```elixir
<.live_component module={Phantom.Dashboard.Overview} id="overview" />
```

The pages are `Phantom.Dashboard.WorthALook`, `Phantom.Dashboard.Calls`,
`Phantom.Dashboard.Clients`, `Phantom.Dashboard.Registry`,
`Phantom.Dashboard.Tasks`, `Phantom.Dashboard.A2A`, `Phantom.Dashboard.AuthFailures`,
`Phantom.Dashboard.SessionTrace`, `Phantom.Dashboard.Overview`, `Phantom.Dashboard.System`, `Phantom.Dashboard.OS`,
`Phantom.Dashboard.Processes`, `Phantom.Dashboard.Supervisors`,
`Phantom.Dashboard.ETS`, `Phantom.Dashboard.Ports`, `Phantom.Dashboard.Errors`,
`Phantom.Dashboard.CallLatency`,
`Phantom.Dashboard.Metrics`, `Phantom.Dashboard.Trace`,
`Phantom.Dashboard.Phoenix`, `Phantom.Dashboard.DBPool`,
`Phantom.Dashboard.DBStats`, `Phantom.Dashboard.Oban` and
`Phantom.Dashboard.Broadway`. Each takes
`runtime_opts` too.

It keeps its node picker and Refresh, and takes your application's styles. The
LiveView it's in decides who may see it. With Lumis, the SQL on DB stats has its
classes, so the stylesheet of any [Lumis theme](https://hexdocs.pm/lumis)
colors it.

On Processes, those around a process are text there, not links.

Processes, Supervisors and Broadway have no maps there, and Session trace no diagram, until your application serves the
script that draws them. Copy
`deps/phantom_mcp_dashboard/assets/pele.min.js` to `priv/static/assets`, add the
hook to your `app.js`:

```javascript
import "../../deps/phantom_mcp_dashboard/assets/map.js"

const liveSocket = new LiveSocket("/live", Socket, {
  hooks: { RuntimeMap: window.RuntimeMap }
})
```

and say where the script is:

```elixir
<.live_component
  module={Phantom.Dashboard.Supervisors}
  id="supervisors"
  map_script={~p"/assets/pele.min.js"}
/>
```

LiveView logs what a form was sent with at the debug level, and Session trace's can be sent
with a whole session ID. The dashboard turns that log off for itself. For a LiveView of yours,
use `use Phoenix.LiveView, log: false`, or add `"session_or_trace_id"` to Phoenix's
`:filter_parameters`.

## Reading from code

The dashboard reads through functions you can call too, such as
`Phantom.Tools.Runtime.memory/2`. See
[Reading from code](`m:Phantom.Tools.Runtime#module-reading-from-code`).
