# Runtime Tools

Phantom ships tools that let an agent look inside your running application.
You mount them in your own router with `mount_runtime_tools` and
`mount_dev_tools`, which add them as ordinary tools, and you decide who may
call them.

- `Phantom.Tools.Runtime` reads the running system: versions and loaded
  applications, memory, the machine's CPU, memory, swap and disks, processes,
  ETS, DETS and Mnesia tables, ports, supervision trees, database connection pools and
  statistics, short traces, recent errors, timings from telemetry, your own
  metrics, a Phoenix application's endpoints, routes, LiveViews, channels and
  PubSub topics, Oban's queues and jobs, and Broadway's pipelines, and evaluates
  code.
  Its read-only tools are safe to mount in production behind your own
  authorization.
- `Phantom.Tools.Dev` helps while you build: docs and source locations for any
  loaded module, recent logs, and SQL through your Ecto repo. Mount it in
  development only.

For people rather than agents, see the [Runtime Dashboard](runtime_dashboard.md).

| Tool | Reads |
| --- | --- |
| `runtime_system` | OTP, Elixir, Phoenix and app versions, architecture, every loaded application, and the environment variables you name |
| `runtime_memory` | memory by category, counts against their limits, allocators, I/O, CPU and I/O run queues, uptime |
| `runtime_os` | the machine's CPU load and use, memory, swap and disks, from Erlang's `os_mon` |
| `runtime_processes` | processes ranked by memory, heap size, reductions or message queue, filtered, such as by LiveView or a part of a name, or grouped |
| `runtime_process` | one process: label, initial call, stacktrace, links, monitors, ancestors, stack size, garbage collection |
| `runtime_ets` | ETS tables with their size and memory, or the DETS or Mnesia tables |
| `runtime_ports` | ports and sockets with their addresses, state, type and total bytes in and out, or their bytes per second over a window |
| `runtime_port` | one port or socket: its traffic, options, memory, links and monitors, and for a TLS connection its protocol, cipher and the peer certificate's subject |
| `runtime_supervisors` | the applications' supervision trees, with the processes linked to their workers |
| `runtime_db_pool` | database connection pools: who holds each connection and where, and who waits and how long |
| `runtime_db_stats` | one of your database's statistics, such as index use, table sizes, cache hits, bloat or locks |
| `runtime_trace` | who sends to a process, calls per function, how long a module's functions take, or a process's exits, for a short window |
| `runtime_call_latency` | one GenServer over a short window: each message's mailbox wait and handling time, its callers, how busy it was |
| `runtime_errors` | errors logged, grouped by who failed and why, with the latest crash's stacktrace |
| `runtime_phoenix` | a Phoenix application's endpoints, unreachable routes, LiveViews by view, channels by module, or PubSub subscribers by topic |
| `runtime_telemetry` | over a short window, the time taken by requests, LiveView callbacks, channel messages, Ecto queries, Oban jobs and HTTP calls, slowest first |
| `runtime_metrics` | the metrics your application defines with `Telemetry.Metrics`, summarized by their tags, and their history |
| `runtime_oban` | Oban's queues with their backlog and producers, or its stuck, retrying, discarded, scheduled or unique jobs |
| `runtime_broadway` | Broadway's pipelines with each stage's processes, options and messages waiting, and what it handled and failed in the last 10 minutes |
| `runtime_eval` | evaluates Elixir code on the node, after reloading changed code |
| `get_docs` | docs for a module or function |
| `get_source_location` | the file and line of a module or function, or a dependency's folder |
| `get_logs` | recent log lines, without Phantom's own |
| `execute_sql` | runs SQL through an Ecto repo |

## Development

Mount both sets, and keep logs for `get_logs`:

```elixir
defmodule MyApp.MCP.Router do
  use Phantom.Router, name: "MyApp", vsn: "1.0"

  if Mix.env() == :dev do
    mount_dev_tools repo: MyApp.Repo
    mount_runtime_tools metrics: MyAppWeb.Telemetry
  end
end
```

```elixir
# lib/my_app/application.ex
children =
  [
    MyApp.Repo,
    MyAppWeb.Endpoint
  ] ++ if(Mix.env() == :dev, do: [Phantom.Tools.Dev.LogBuffer], else: [])
```

`metrics:` names the module whose `metrics/0` returns your
`Telemetry.Metrics`, for `runtime_metrics`. Leave it out when you have none.

Each tool brings its description and schemas. With more than one repo, list
them: `mount_dev_tools repo: [MyApp.Repo, MyApp.AnalyticsRepo]`. A call then
picks one by name, such as `MyApp.AnalyticsRepo`, and gets the first if it
names none. Without the `repo:` option, a call can name any loaded repo, or
name none and get the first of your app's `:ecto_repos`, found through the
Phoenix endpoint serving the request.

When that endpoint reloads code, `runtime_eval` recompiles what changed
before it runs the code, so an agent that just edited a file calls the new
version. If the code doesn't compile, the call returns the compiler's output
and runs nothing. Over stdio there's no endpoint; name one with
`mount_runtime_tools endpoint: MyAppWeb.Endpoint`, and likewise
`mount_dev_tools endpoint: ...` for the repos.

`get_source_location` takes `dep:plug` for the folder of a dependency.
`get_logs` filters by level, text or `regex`, and leaves out what Phantom
logs and what the built-in tools log while they run, such as the queries of
`execute_sql`.

Serve the router only on your machine in development, for example with
`Phantom.Plug`'s default origin checks and your endpoint bound to localhost.

## Production

> #### At your own risk {: .error}
>
> An agent inspecting production can have severe consequences. Even
> read-only tools add load to a live node, and what they return reaches the
> model and whoever reads its output. Mount them in production only if you
> accept that risk.

In production, mount the read-only runtime tools and let only your staff use
them. Authorize in `c:Phantom.Router.connect/2`, which runs on every request:
`Phantom.Session.allow_tools/2` hides the tools a caller may not use and
refuses calls to them.

```elixir
defmodule MyApp.MCP.Router do
  use Phantom.Router, name: "MyApp", vsn: "1.0"

  alias Phantom.Session

  @runtime_tools ~w[runtime_system runtime_memory runtime_os
                    runtime_processes runtime_process runtime_ets
                    runtime_ports runtime_port runtime_supervisors
                    runtime_call_latency
                    runtime_errors runtime_phoenix runtime_db_pool
                    runtime_db_stats runtime_telemetry runtime_metrics
                    runtime_oban runtime_broadway]

  mount_runtime_tools only: [
                        :runtime_system,
                        :runtime_memory,
                        :runtime_os,
                        :runtime_processes,
                        :runtime_process,
                        :runtime_ets,
                        :runtime_ports,
                        :runtime_port,
                        :runtime_supervisors,
                        :runtime_call_latency,
                        :runtime_errors,
                        :runtime_phoenix,
                        :runtime_db_pool,
                        :runtime_db_stats,
                        :runtime_telemetry,
                        :runtime_oban,
                        :runtime_broadway,
                        runtime_metrics: [metrics: MyAppWeb.Telemetry]
                      ]

  # ... your other tools

  def connect(session, conn) do
    with {:ok, user} <- MyApp.Auth.verify_bearer(conn) do
      session = Session.put_principal(session, "user:#{user.id}")
      {:ok, if(user.staff?, do: session, else: hide_runtime_tools(session))}
    end
  end

  defp hide_runtime_tools(session) do
    tools =
      for tool <- Phantom.Cache.list(nil, __MODULE__, :tools),
          tool.name not in @runtime_tools,
          do: tool.name

    Session.allow_tools(session, tools)
  end
end
```

The read-only tools collect metadata only. They never read process state,
process dictionaries, what's in a table or message contents, except that
`runtime_phoenix` sizes a few LiveViews' assigns and `runtime_db_pool` reads
a few keys, both below. Two query your database: `runtime_oban` for job
metadata, and `runtime_db_stats` for its statistics. `runtime_metrics` returns the tags your own metrics take from
event metadata. Their results are cut
to a size, and say so in `truncated` and `notes`. Collection runs at low
priority with a deadline.

`runtime_system` returns no environment variables unless you name them in
`:env_keys`, and a call can't ask for others:

```elixir
mount_runtime_tools only: [
                      :runtime_memory,
                      runtime_system: [env_keys: ["PHX_HOST", "POOL_SIZE"]]
                    ]
```

Their values reach the model as they are, so never name a secret, such as
`SECRET_KEY_BASE` or a `DATABASE_URL` with its password. One that isn't set
shows as null. `app` is the application your router belongs to, with its
`app_version`. When the applications don't fit `:max_bytes`, the list is cut,
`truncated` is true, and `application_count` still counts them all.

`runtime_memory` counts the memory the allocators took from the OS in
`allocated_bytes`, and the part of it in use in `allocator_used_bytes`. A wide
gap means fragmentation; call it with `allocators: true` to see which
allocator holds it. Each has its `max_allocated_bytes` since the node started.
The VM keeps that maximum per scheduler, and they may peak at different times,
so take it as an estimate. `io_input_bytes` and `io_output_bytes`
count what went through ports since the node started, which leaves out sockets
of the `socket` backend. `run_queue` is the sum of `cpu_run_queue` and
`io_run_queue`, the work waiting for a dirty I/O scheduler.

`runtime_os` reads the machine under the VM through Erlang's
[`os_mon`](https://www.erlang.org/doc/apps/os_mon/os_mon_app.html), which comes
with OTP but runs only when your application lists it:

```elixir
# mix.exs
def application do
  [
    mod: {MyApp.Application, []},
    extra_applications: [:logger, :runtime_tools, :os_mon]
  ]
end
```

The tool never starts it. Without it, the call returns no rows and a note that
says how to add it. Once it runs, `os_mon` also checks memory and disks on its
own and logs an alarm when one is almost full.

- `cpu_percent` is the share of all CPUs' time spent busy over `window_ms`, one
  second by default. Time waiting for I/O or taken by other virtual machines
  counts as not busy.
- `load_1m`, `load_5m` and `load_15m` are the load averages that `uptime`
  shows. Compare them with `cpu_count`.
- `memory` has the `total_bytes`, `available_bytes`, `free_bytes`,
  `cached_bytes` and `buffered_bytes`, and `swap` the `total_bytes` and
  `free_bytes`. What the OS doesn't report is null: on macOS that's the
  cached and buffered memory and all of `swap`.
- `disks` are the local mounts with their `total_bytes` and `used_percent`,
  fullest first, as of `os_mon`'s last check. It checks every 30 minutes by
  default; its `disk_space_check_interval` setting changes that. When they
  don't fit `:max_bytes`, the list is cut, `truncated` is true, and
  `disk_count` still counts them all.

When one of `os_mon`'s services is turned off, or doesn't answer within
`window_ms` plus half of `:timeout`, its fields are empty and a note says so.
`cpu_percent` alone is empty, with a note, when `os_mon` restarts or a CPU
comes or goes during the window, since the reading would then count from when
the machine started.

> #### In a container {: .warning}
>
> On Linux, `os_mon` reads `/proc`, which in a container usually describes the
> host. `cpu_count`, `cpu_percent`, the load averages, `memory` and `swap` are
> then the host's, whatever the container's own limits. A container limited to
> 2 of 16 CPUs shows about 13% when it uses all it may. `disks` are the
> container's own mounts.

That was tested with OTP 29 on macOS, and on Linux in Docker (cgroup v2), with
and without CPU and memory limits. It wasn't tested on Kubernetes, on Linux
outside a container, under runtimes that replace `/proc` such as LXCFS or
gVisor, or on Windows, where `os_mon` has no CPU readings.

A process's label, set with `Process.set_label/1`, is returned as Elixir writes
it, such as `{:import_job, 42}`, by `runtime_processes`, `runtime_process`,
`runtime_supervisors`, `runtime_call_latency` (for `callers`) and
`runtime_errors`. They read that one key of the process dictionary, and cut a
long label. `runtime_errors` puts errors whose labels differ only in a value,
such as an ID, in one row, with the label of the latest.

To find a process, give `runtime_processes` a part of its label, registered name
or initial call as `name`, in uppercase or lowercase. Each node filters all its
processes before it cuts them to `limit`.

> #### Labels reach the model as they are {: .warning}
>
> A label can hold an ID, an email address or a token, and each tool that shows
> it sends it to the model and whoever reads its output. Phoenix labels a channel
> with its topic, such as `"room:42"`. Don't put a secret in a label.
>
> Only the ID in the label of a Phoenix socket is masked, such as
> `"users_sessions:*"`, since `phx.gen.auth` puts the session token in it.

`runtime_process` also reports a process's `group_leader`, `stack_size` in
words, `garbage_collection` settings with the minor collections since the last
full one, `error_handler`, and in `suspending` the processes it has suspended,
each with its count of `active` and `outstanding` suspends.

`runtime_supervisors` lists under each worker the processes linked to it that
no supervisor started, such as a helper it started with `start_link`, and
under those their own. Such a row has the type `linked`, the pid it's linked
to in `linked_to`, and no `id` or `supervisor`. When it's a supervisor itself,
its children follow as usual. Only processes of the same application on the
same node count, each once, so one linked to two workers shows under the
first. These rows count toward `max_depth` and the row and byte caps.
`:max_collect` also caps how many links are read on each node, those to
supervisors and ports included. When that leaves some unread, `truncated` is
true and a note says so. Each supervisor has a tenth of `:timeout` to list its
children, and all of them share half of it. One that doesn't answer has a row
with its name in `supervisor` and the reason in `error`, and the other rows
still come back. Once that half is used up, the supervisors left aren't asked,
and have such a row too.

`runtime_errors` returns what your application logged at `:error` and above:
a crash's exception module or exit class, such as `KeyError` or
`:timeout in GenServer.call/3`, with where it failed and the stacktrace
without arguments. It never shows an exception's message or the terms a
reason carries, since a `KeyError` or `MatchError` message can show a
process's state. Nor does it show a logged message, or a crash report's state
or last message: an error logged without a crash shows only where it was
logged. To see errors logged before the call, add
`Phantom.Tools.Runtime.ErrorBuffer` to your supervision tree:

```elixir
children = [
  # ...
  Phantom.Tools.Runtime.ErrorBuffer
]
```

It keeps the latest 500 errors (`:max_errors`) in a fixed number of slots,
through a `:logger` handler that runs only for errors, in the process that
logged them. Without it, `runtime_errors` listens for `window_ms` (one second
by default), one call at a time per node, and removes its handler afterwards.

`runtime_ets` lists the ETS tables, or with `kind` the `dets` or `mnesia` tables or `all`
of them, never what's in them:

- A DETS table has its `type`, `size` in objects and `file_size` in bytes, and ranks by
  its file's size. Only those open on the node are listed.
- A Mnesia table is listed on each node that has a copy of it, with its `type`, its
  `storage` there, `size` in objects, `memory` in bytes and the nodes in `copies`. The
  `memory` of one that's only on disk, with the storage `disc_only_copies`, is the size of
  its file.
- With `all`, each table has its `kind` and its `bytes`: its memory, or the size of its
  file. One that Mnesia keeps is listed once, as Mnesia's.

Mnesia keeps its tables in ETS and DETS, so those are listed there too, with their
`mnesia_storage`. Where Mnesia isn't in the release or doesn't run, a note says so. The
tool never starts it.

Each DETS and Mnesia table has a tenth of `:timeout` to answer. One that doesn't has a row
with the reason in `error`, before the other rows, which still come back. So does one whose
file fails while it's read, such as on a full disk. DETS reports that only once: later
reads have the table's size again, even if it can't be used. `window_ms` only
measures with the kind `ets`.

`runtime_ports` lists the node's ports and its open sockets: those of the
default `inet` backend, which are ports, and those of the newer `socket`
backend, which aren't, whether opened by `:gen_tcp` or `:gen_udp` with
`inet_backend: :socket` or by `:socket` itself. It can't see a socket opened
with `:socket`'s `use_registry: false`, which Erlang keeps off its list, and
doesn't note it. Each socket has a `state`, the flags Erlang reports, such as
`["listen", "open"]` on one backend and `["bound", "listening"]` on the other;
a `type`, such as `stream` or `dgram`; and a `module`, such as `inet_tcp`,
`gen_tcp_socket` or `socket`. These are null for a port that isn't a socket. A
socket of the `socket` backend has its module as its `name`, and no `port` or
`queue_size`, so it ranks as an empty queue. It goes by its `socket`, such as
`#Socket<0.1.2.3>`. A port that runs a command has only the program as its
`name`, with `…` for the arguments, which can hold a secret. A program whose
path has a space in it is cut there too, unless the port runs it by its full
path with `:spawn_executable`. `:max_collect` and the row and byte caps count
ports and sockets together.

`input` and `output` are the bytes in and out since the port opened. With
`window_ms`, `runtime_ports` reads them twice, that window apart, and each row also has
`input_delta` and `output_delta`, the bytes in and out during the window, and
`input_per_s` and `output_per_s`. To find the connections with the most traffic now,
pass `order_by` too: `input` and `output` then rank by the bytes per second. A port that
opens or closes during the window is left out.

Erlang doesn't count the bytes of a file sent with `:file.sendfile/2` from a socket of the
default `inet` backend, so neither `runtime_ports` nor `runtime_port` has them. That's how
Bandit sends a static file or a download over HTTP without TLS, so such a connection looks
almost idle. Those of the `socket` backend are counted.

`runtime_port` reads one of them in detail. Pass a row's `port`, `socket` or
`registered_name` as `port`, and its `node` in `nodes`, since an ID means
something only on its own node. Without `nodes`, it looks on the node that
serves the request, and refuses an ID that has another node's number, such as
`#Port<21234.5>`. A row has:

- `traffic`: the bytes and packets received and sent, the largest and average
  packet each way, and in `pending_bytes` what waits to be sent. A port that
  isn't a socket has only its bytes, and a socket of the `socket` backend has no
  `pending_bytes`.
- `options`: `buffer`, `recbuf`, `sndbuf`, `active`, `nodelay`, `keepalive` and
  `packet`, those that apply to the socket. For a TLS connection they're those
  of the TCP socket under it.
- `id`, `registered_name`, `memory`, `os_pid`, `links`, `monitors` and
  `monitored_by`, for a port.
- `tls`: the `protocol`, the `cipher` and in `peer_subject` who the peer's
  certificate is for, for a TLS connection.

Without a group that doesn't apply, its value is null. A process answers for the
options of a socket of the `socket` backend, and for a TLS connection. When it's
stuck, the group is null after a second, or half of `:timeout` when that's less,
and `unanswered` names it. The tool never returns what a port sends or receives,
a key, or of a certificate more than the `CN`, `O`, `OU`, `L`, `ST` and `C` of
its subject, as they are. `peer_subject` is empty for a certificate that has
none of them, and null without a certificate.

`runtime_phoenix` is read-only. It reports an endpoint's settings from an
allow-list, never its `secret_key_base`, salts or session options, and a
route's action but not a forwarded plug's options. It
counts PubSub subscribers by topic with IDs and tokens masked, since a topic
can hold a secret, such as the session token in `phx.gen.auth`'s
`users_sessions:` topics: `room:lobby` stays, `room:123` and
`users_sessions:<token>` show as `room:*` and `users_sessions:*`. Only parts
that look like names stay; see `Phantom.Tools.Runtime.mask_topic/1`. Pass
your own function as `:mask_topic` to show more or less. It finds LiveViews
and channels by the process label Phoenix 1.8 and LiveView 1.1 give them,
reading only that key of each process dictionary; with older versions both
lists are empty. To show which
assigns hold the largest LiveView of each of the first few views, it reads
that process's state with `:sys.get_state` and half of `:timeout` to answer,
and reports assign names and their sizes as encoded, never their values.
That pauses the LiveView while its state is copied into a short-lived process.
The `:max_assigns` option, `3` by default, caps how many LiveViews it reads;
`max_assigns: 0` never reads state. It's mounted only when your application
depends on Phoenix, even if `:only` names it.

An unreachable route is one an earlier route answers for every request it
would match, as Phoenix itself decides for a sample request. The check can
miss a route that only a trailing glob, a `forward` or `match :*` hides
behind a narrower earlier route, and it lists a route that differs from an
earlier one only by its host scope.

`runtime_db_pool` reads the connection pools of DBConnection, which
Postgrex, Ecto, MyXQL and Tds use, without calling the pool, so it answers
even when the pool is overloaded. It reads from DBConnection's internal
tables the processes holding connections and the pids and wait times of the
callers queued for one, and from the pool's process dictionary its
connection module. It counts the connections that haven't connected, still
connecting or waiting to retry, from the children of the supervisor
DBConnection starts them under; a healthy connection counts as `unconnected`
too for the moment the pool pings it after idling. All those supervisors
share half of `:timeout` to answer; when one doesn't, its pool's
`unconnected` is null and a note says so. An
exhausted pool's holders and waiters are cut to fit `:max_bytes`, with a
note, so its row and counts still come back. With
`window_ms`, it also reads each held connection's
checkout reference twice, that window apart, and reports the holders that
kept the same checkout throughout in `held_ms_at_least`. It never reads the
connections' state. These internals
are DBConnection 2.x's; a future version may change them, and the tool would
then find no pools.

`runtime_db_stats` returns one of your database's own statistics, the ones on
LiveDashboard's Ecto Stats page. The queries are those of a library for your
database, which Phantom doesn't depend on, so add it yourself:

| Database | Library |
| --- | --- |
| PostgreSQL | [`ecto_psql_extras`](https://hexdocs.pm/ecto_psql_extras) |
| MySQL, MariaDB | [`ecto_mysql_extras`](https://hexdocs.pm/ecto_mysql_extras) |
| SQLite | [`ecto_sqlite3_extras`](https://hexdocs.pm/ecto_sqlite3_extras) |

Without it, a call returns a note that names the one to add. The tool is
mounted only when your application depends on Ecto SQL, even if `:only` names
it. `show` picks the statistic by the library's name for it. On PostgreSQL,
`diagnose` is a good start: it checks the cache hits, bloat, and unused,
duplicate and missing indexes at once. `calls` and `outliers` need the
`pg_stat_statements` extension there, and `ssl_used` needs `sslinfo`. A note
says so when it's missing, or which statistics the database does have. The
libraries' own limits stay, such as the ten slowest queries of `outliers`.
`name` returns only the rows with a value that contains it, such as a table's
name.

It only reads. It never offers `ecto_psql_extras`'s `kill_all`, which ends
every other connection, or `mandelbrot`, and a statistic that a library adds
later isn't offered until Phantom lists it.

> #### Statements can hold your data {: .warning}
>
> The SQL of a running statement can hold any value your application or a
> person at a console put in it. So `runtime_db_stats` leaves out the columns
> with SQL in `locks`, `all_locks`, `long_running_queries`, `blocking`, `calls`
> and `outliers`, in MySQL's `connections`, and in `table_schema`, a column's
> default, and the message of the `outliers` check in `diagnose`. To return
> them to the model, cut to 1,000 characters each, mount it with
> `runtime_db_stats: [sql_text: true]`.

What's left still names your schemas, tables, columns and indexes. In
`connections`, and on MySQL in `long_running_queries` too, it also names the
database's users and the addresses they connect from.

With one repo running, it asks that one. With several, a call names one in
`repo`. The `:repo` option limits the tool to one or a list, and a call that
names none then gets the first that runs:
`runtime_db_stats: [repo: [MyApp.Repo, MyApp.AnalyticsRepo]]`. A repo started
under another name than its module's isn't found.

Each call takes one connection of the pool your application uses, for at most
half of `:timeout`, so 2.5 seconds by default. A statistic that takes longer is
an error, and costs the pool that connection, which it replaces. PostgreSQL
is told to cancel the query. Sizes, `bloat` and SQLite's `integrity_check`
take longer the larger the database is, and `diagnose`, `missing_fk_indexes` and
`missing_fk_constraints` make a query for each table: with 2,000 tables, those
three didn't finish in 2.5 seconds. Raise `:timeout` for such a schema. Nodes
that share a database return the same rows, so ask one.

That was tested with SQLite, PostgreSQL 18, `calls` and `outliers` included,
and MySQL 8.4, on databases with little data. It wasn't tested on a large
database or on MariaDB. A MySQL or MariaDB server may go on with a query that
was cut off.

`runtime_telemetry` is read-only. It attaches `:telemetry` handlers for
`window_ms` (five seconds by default) and always detaches them, at the latest
when the window ends, also when the call fails or is cancelled. Each row has a `count`, how many ended in `errors`,
and the p50, p95 and max in microseconds, with the slowest p95 first. Rows by
`section`, one of which `show` can pick:

- `requests`: Phoenix requests by method and route, such as
  `GET /users/:id`. A request forwarded to another Phoenix router counts for
  both routes.
- `live_view`: each LiveView's `mount`, `handle_params`, `handle_event` and
  `render`, and each LiveComponent's `update` and `handle_event`.
- `channels`: incoming messages by channel module and event, and joins as
  `(join)`.
- `ecto`: queries by repo and table, with the wait for a pool connection in
  `queue_p50_us`, `queue_p95_us` and `queue_max_us`. The time taken includes
  that wait. A query without a table, such as raw SQL, shows as `(no table)`,
  and one with its own `:telemetry_event` isn't seen.
- `oban`: jobs by worker and queue, with their time waiting in the queue in
  the same `queue_*` fields, apart from the time taken.
- `http`: calls through Finch, and so Req, by method and host. Finch emits no
  event for `Finch.async_request/3`, which Req uses for `into: :self`, so
  those calls aren't seen.

It sees only what finishes during the window, so an empty section means that
nothing did, or that the library isn't there. It never keeps params, SQL, job
arguments, or a request's path or query. The client names LiveView and
channel events, so IDs and tokens in those are masked as in
`Phantom.Tools.Runtime.mask_topic/1`.

Its handlers run in the process that emitted each event, a request's own for
example, and add a few microseconds: they write one small row to an ETS table,
and the timings are worked out after the window. After `:max_events` (10,000
by default) it stops early and says how far it got. Names after the first
1,000 (`:max_names`) count together as `(other)`. Only one call at a time
listens on a node.

`runtime_metrics` summarizes the metrics your application defines with
[`Telemetry.Metrics`](https://hexdocs.pm/telemetry_metrics), the ones
LiveDashboard charts. It doesn't need LiveDashboard or Phoenix. Name the module
whose `metrics/0` returns them, or a `{module, function}`, and optionally
LiveDashboard's own
[`metrics_history`](https://hexdocs.pm/phoenix_live_dashboard/metrics_history.html)
callback:

```elixir
mount_runtime_tools only: [
                      :runtime_memory,
                      runtime_metrics: [
                        metrics: MyAppWeb.Telemetry,
                        metrics_history: {MyAppWeb.MetricsStorage, :metrics_history, []}
                      ]
                    ]
```

> #### Tags reach the model {: .warning}
>
> A metric's tags are returned as they are, and so are the labels of its
> history. A metric tagged with a user's ID, an email address or a path with a
> token in it sends that to the model and whoever reads its output. Check your
> metrics' `:tags` before you mount the tool.

It reads the last 10 minutes from a `Phantom.Tools.Runtime.MetricsBuffer`. Add
one with the same metrics to your application's supervision tree:

```elixir
children = [
  # ...
  {Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry}
]
```

Its rows have `source` `buffer`, and the time of their first event in
`first_at`. Each node reads its own buffer. A node without one has no figures,
and nor does one whose buffer keeps other metrics than the tool's, since their
tags may be ones you left out for the model: a note says which it is. The buffer
keeps the list from when it started, so restart it after you change your
metrics, also when your code reloads. If you gave the buffer a `:name`, pass it
as `:metrics_buffer`.
When a metric has more combinations of tags than the buffer's `:max_tag_sets`,
a note counts the events left out.

Each row is one metric with one set of `tags`, its `type`, its `unit` and its
`count`, and by type:

- `counter`: only the `count`, of events, whatever they measured.
- `sum`: the `sum`.
- `last_value`: the `last` one.
- `summary` and `distribution`: `min`, `avg`, `p50`, `p95` and `max`.

These cover the last 10 minutes, not the time since the application started.
Each metric's busiest tags come first, then each one's second busiest, so a
metric with many tags doesn't crowd out the others. `name` reads only metrics
whose name contains it. A note names the metrics that had no events.

With `:metrics_history`, the callback is called once for each metric, and what
it returns comes as rows with `source` `history`, summarized in the same way by
`label`, with the time of the first and last measurement in `first_at` and
`last_at`. It reads the latest `:max_events` measurements of each metric (10,000
by default), also on a node without a buffer. It and your metrics function share
half of `:timeout`, and a metric whose history fails or doesn't arrive in time is
named in a note.

A tag value that's text over 255 bytes shows as `*`, and so does a list, map,
tuple, pid, or a struct that can't be turned into text. A metric's own `:keep`,
`:measurement`, `:tags` and `:tag_values` functions run in the process that emitted the
event, as they do for any reporter. When one of them raises, or a measurement
isn't a number, a note counts those events, and the other metrics go on.

`runtime_oban` shows one view of an Oban instance at a time, and changes
nothing: it can't retry, cancel or pause. Name the instance when it isn't the
default `Oban`: `mount_runtime_tools oban: MyApp.Oban`. It's mounted only when
your application depends on Oban, 2.19 or later, even if `:only` names it.

- `queues`: each queue's jobs by state, how long its oldest available job has
  waited, and its producers: their node, whether they're paused or shutting
  down, their limit and how many jobs they run. A producer that doesn't answer
  has `responding: false`. `running` and `limit` add up those of every
  producer, and `paused_count` counts the paused ones, also past the ten
  producers listed. A queue with jobs and no producers is one nothing
  works on, at least on the nodes the tool can see.
- `stuck`: jobs that have been executing for `older_than_s`, ten minutes by
  default. `holder` says whether a producer still runs each: `running`;
  `orphaned`, when the producer of its queue on the node that took it answers
  but doesn't run it; `node_not_seen`, when Oban Met hears nothing from that
  node; or `unknown`. A node Met doesn't hear from can be down or cut off, but
  it can also run without Met or have stalled producers, so its job may still
  be running. Met still has the last check of a producer that stalled less
  than 30 seconds ago, so a job on another node isn't `orphaned` until it has
  run for 35. When a node runs a second Oban instance over the same table
  without Met, or its producer has stalled, only that node can tell, so ask it
  too, with `nodes`.
- `retrying`, `discarded` and `scheduled`: the next to retry, the latest
  discarded and the soonest due first, so overdue scheduled jobs lead.
- `unique`: for each worker with `unique` options, the unfinished jobs in its
  unique states, and in `conflicts` whether the latest is within the period,
  or null when there were too many to count.
  Oban doesn't record conflicts, so this shows what a new job can conflict
  with, if its unique fields match too. Finished jobs aren't counted.

When [Oban Met](https://hexdocs.pm/oban_met) runs, `queues` takes its counts,
which cover the cluster's producers and don't query the table, and adds what
each queue did in the last ten minutes: `available_by_minute`, the most jobs
available in each, or null when Met counted none, such as while the table is
empty; `finished_per_min` and `failed_per_min`, over those ten minutes or since
the node started, if that's later; and `run_p95_ms` and `wait_p95_ms`, how long
95% of the jobs ran and waited at most, within 2%. A job counts each time it
ran, and as failed when it's then retried or discarded. For up to ten minutes
the rates can read too low after Met restarts without its node, and too high on
a node that just started, when another node's Met hands over what ran before.
Met keeps these in memory, so they start over when it does. Past 50,000 jobs in
a state, Met estimates that state's counts on Postgres, so even a small queue's
can be off. The oldest available job's age still comes from a query. Without
Met, a query counts at most `:max_collect` jobs of each state, shared between
the queues that have any, and a note says when a count stopped there; the
producers are those of the node asked. A note says which source it was. Jobs
`completed`, `cancelled` or `suspended` aren't counted.

A job's `args` and `meta` are never read from the database, and of its errors
only the exception's name, attempt and time are returned: a message can quote
the args. Tags are returned, so don't keep secrets in them. The queries are
Ecto's and only select. `queues` without Met makes up to ten short ones and
the rest one, with half of `:timeout` for them all, on one connection of the
pool your application uses. A query that runs out of time costs the pool that
connection, which it replaces; on Postgres the server is told to cancel the
query. Nodes that share a database return each job once.

`runtime_broadway` shows each [Broadway](https://hexdocs.pm/broadway) pipeline with
its stages, in the order messages go through them, and changes nothing. It's mounted
only when your application depends on Broadway, even if `:only` names it. A stage has
the options that set its pace, such as `max_demand`, `batch_size` or the rate limit,
how many of its processes run, and the messages waiting in their mailboxes.

To see what the stages do, add a `Phantom.Tools.Runtime.BroadwayBuffer` to your
supervision tree, before your pipelines:

```elixir
children = [
  # ...
  Phantom.Tools.Runtime.BroadwayBuffer,
  MyApp.Pipeline
]
```

Each stage then has figures of the last 10 minutes, or since the buffer started. The
rates divide by at least one minute:

- `messages` and `messages_per_min`. A pipeline's are those of its processors.
- `failed` and `failed_per_min`, for processors and batch processors. A message fails
  once at most, so a pipeline's are the sum of both.
- `p50_us` and `p95_us`: for processors the time of one message, for batch processors
  that of one batch.
- `busy`: the share of their time the stage's processes worked, from 0 to 1. A stage
  near 1 holds up the ones before it.

Producers have none of these, because Broadway has no telemetry for them. Each node
counts its own pipelines, so each needs a buffer.

A message, its data and its metadata are never returned or kept, and neither are a
pipeline's `context` and the options of its producer's module, which can hold
credentials.

`runtime_trace` is read-only too, but it turns on tracing for up to its
window, one trace at a time per node. Tracing every send or call costs the
node something while it runs. Mount it in production when you'd otherwise
reach for a remote console to trace.

Its `durations` mode times each call to a module's functions, and returns the
calls, p50, p95 and max of each function, slowest p95 first. Name a `process`
too to time the calls of that one alone. Its trace messages have each call's
function, arity and return stack, and where it returned to, never an argument
or a result. Every call sends the tracer a message, and most send a second one
when they return, so the node is protected from a module that's too busy:

- It first counts the module's calls for 100 ms, without messages. Above
  100,000 calls a second, it doesn't start, and the reply says to pick one
  process or another module.
- In case the calls come after that check, a process of its own reads the
  messages, and exits when more than 5,000 wait, as `redbug` does. In tests with
  16 busy processes, up to 80,000 waited, in 22 MB, before it had exited.
- It stops after `:max_events` messages, which is about 5,000 calls by
  default, and returns what it timed until then.

What the times mean:

- A call's time includes the calls it makes and what it waits for. A function
  that ends in a call to another includes that one too.
- `unfinished` counts the calls that hadn't returned when the trace ended, or
  whose process exited. They're in `calls`, but have no time.
- Nor has a call whose end the trace can't tell. It knows each call's nearest
  four callers, so it can't tell the end of one that raised and was rescued
  further up, or of some calls around a function that calls itself.
- When a function that rescues is used inside itself, such as a wrapper around
  a wrapper, and the inner one rescues a call four or more callers down, a call
  between the two can have a time that's too short.
- A call that was already running when the trace began isn't seen.
- A function that calls itself counts each of those calls. When it does so in
  a loop such as `Enum.map/2`, or more than once on one line before it returns,
  some of its times can be wrong, since the trace can't tell which of the calls
  returned.
- Tracing adds 1 to 2 µs to each call, which its own time and its callers'
  times include. So don't rely on times of a few microseconds.

`runtime_call_latency` traces one GenServer for up to its window, and shares
`runtime_trace`'s one trace at a time. It's safe to mount in production: it
costs that process alone something, in proportion to how many messages it
gets. Its callbacks are traced by arity, so the state is never copied: only
the reply tag of a call, and the message a cast or other message's callback
got. Each message it receives is copied to the tracer, which keeps only its
kind, such as `call :get` or `info :tick`, and the tag or a hash that pairs it
with the callback that handles it. It times each message from its arrival in the mailbox
to its callback starting (wait) and to the callback returning (handling), and
reports them by request with p50, p95 and max:

- `summary`: the share of the window the process was busy, the messages it
  handled, and those already queued when the trace began, which count as
  busy time only. A copy of a queued message that arrives again during the
  trace pairs with the later copy, so its wait reads short; the reply says
  so when anything was queued. A callback already running when the trace
  began counts as busy until it returns, seen within 10 ms, and the reply
  says when it was still running at the end.
- `calls`: calls by request, ranked by their total time.
- `messages`: casts and other messages by kind.
- `callers`: who called, with the calls each made and how long each was
  blocked, waiting plus handling, longest first.

`limit` caps the rows returned, the summary among them, shared between the
sections so a long one doesn't crowd out the others. Handling ends when the callback returns, so a call
answered later with `GenServer.reply/2` counts until then, not until the
reply.

### `runtime_eval`

> #### `runtime_eval` runs any code {: .warning}
>
> `runtime_eval` evaluates whatever code the agent sends, with the full power
> of your application: it can read secrets, change data and stop the node.
> Mount it only where you'd give the same people a remote console, and only
> to callers you've authorized for that.

It runs the code in a process of its own, stops it after `:timeout`
(30 seconds by default), and returns the inspected result and anything the
code printed.

## Auditing

Every tool call emits `[:phantom, :dispatch, :start]` telemetry with the
session and the call's arguments. Attach a handler to record who called
which runtime tool:

```elixir
defmodule MyApp.MCP.Audit do
  require Logger

  def attach do
    :telemetry.attach("mcp-runtime-audit", [:phantom, :dispatch, :start], &__MODULE__.handle_event/4, nil)
  end

  def handle_event(_event, _measurements, %{method: "tools/call", params: params, session: session}, _config) do
    with "runtime_" <> _ = name <- params["name"] do
      Logger.notice("#{session.principal} called #{name}: #{inspect(params["arguments"])}")
    end
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok
end
```

Call `MyApp.MCP.Audit.attach()` when your application starts. In `params`, the
values of your own tools' fields with
[`redact: true`](tools.md#redacting-sensitive-arguments) are masked.

## Several nodes

The collecting tools look at the node that serves the request by default. To
look at others, a call names them in `nodes`, or passes `["all"]` for every
connected node. Each row says which node it came from. A node that doesn't
answer in time is listed in `errors`, and the call still returns the other
nodes' rows. `runtime_process` follows the pid to its node. `runtime_port` needs
the row's node in `nodes`. `runtime_trace`,
`runtime_call_latency` and `runtime_eval` run on the node that serves the
request.

## Options

Options after `only:` apply to every tool mounted. To give a tool options of
its own, list it with them in `only:`. Like any keyword list, they come after
the plain names:

```elixir
mount_runtime_tools only: [
                      :runtime_memory,
                      :runtime_ets,
                      runtime_processes: [max_rows: 500],
                      runtime_eval: [timeout: 5_000]
                    ]
```

To mount all but some, name those in `except:` instead:

```elixir
mount_runtime_tools except: [:runtime_eval], metrics: MyAppWeb.Telemetry
```

A tool that a later version of Phantom adds is then mounted too, so check the
changelog when you upgrade, or list the tools in `only:`. A name that isn't a
tool's doesn't compile.

Mounting tools on separate lines works too.

See `Phantom.Tools.Runtime` and `Phantom.Tools.Dev` for every option.

Each mounted tool is handled by a function the macro defines in your router,
named after the tool, such as `runtime_memory/2`. To check something of your
own before a tool runs, declare the tool yourself instead and call the
built-in function from your handler:

```elixir
tool :runtime_eval, description: "Evaluates Elixir code. Staff only." do
  field :code, :string, required: true
end

def runtime_eval(args, session) do
  if MyApp.Auth.may_eval?(session.principal),
    do: Phantom.Tools.Runtime.runtime_eval(args, session, timeout: 5_000),
    else: {:reply, Phantom.Tool.error("Not allowed."), session}
end
```
