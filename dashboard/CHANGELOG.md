## Unreleased

- New: `runtime_dashboard`, a router macro that mounts the Runtime Dashboard:
  LiveView pages of your running nodes. It has no login, so your router must enforce who may
  open it. The [Runtime Dashboard](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
  guide describes each page and option.
- New: pages for the running system. A page that needs something your application doesn't
  have is dimmed in the sidebar and says what to add.
  - Worth a look: what needs someone on any node, worst first. The dashboard opens on it.
  - Overview: uptime, memory, allocators, and counts against their limits.
  - System: versions, loaded applications with their processes, memory and messages waiting,
    and the environment variables you name in `:env_keys`.
  - OS: the machine's CPU, memory, swap and disks. It needs `os_mon`.
  - Processes: the busiest processes, and any one in detail, with a map of those around it.
    Find one by a part of its label, registered name or initial call.
    One with a label shows the label first, with its name or pid in parentheses. Labels
    show as they are, but for the ID in a Phoenix socket's label.
  - Supervisors: each application's supervision tree, as a table or a map.
  - Tables: the largest ETS, DETS and Mnesia tables in one list, with the owners of the ETS
    ones, and any one of those in detail, never the contents.
  - Ports: ports and sockets, any one in detail, and on request their bytes per second.
  - Errors: the errors logged, grouped. `Phantom.Tools.Runtime.ErrorBuffer` keeps them.
  - Call latency: how long one GenServer's messages wait and take, when you ask.
  - Trace: a module's calls and how long each takes (p50, p95 and max), in the order of the
    calls and as a flame graph too, or a process's messages, links and exits, when you ask.
  - Metrics: your own `Telemetry.Metrics`, named in `:metrics`, over the last 10 minutes. It
    needs a `Phantom.Tools.Runtime.MetricsBuffer`.
  - Phoenix: channels, LiveViews and endpoints.
  - DB pool: each pool's connections, and the callers that wait for one.
  - DB stats: your database's statistics. It needs `ecto_psql_extras`, `ecto_mysql_extras` or
    `ecto_sqlite3_extras`. `sql_text: true` adds the SQL.
  - Oban: each queue's jobs and limit, and with Oban Met its throughput.
  - Broadway: each pipeline and its stages, as a table or a map, never a message. With a
    `Phantom.Tools.Runtime.BroadwayBuffer` also their throughput, failures and times over
    the last 10 minutes.
- New: pages for MCP traffic. Most of what they show is from the call history, which is off
  until you turn it on.
  - Calls: how often each tool, prompt and resource fails, how long it takes, and the latest
    failures.
  - Clients: who connects, with their sessions, calls and failures.
  - Registry: what each MCP router has now, and the names called that no router has.
  - Tasks: the tasks that tools started, and the questions that wait on a client.
  - A2A: what other agents ask of yours, and whether pushes to their webhooks arrive.
  - Session trace: the requests of one session, caller or trace ID, as a table or a diagram.
  - Auth failures: the requests turned away, by reason. It needs `auth_failures: true`.
- New: `Phantom.Dashboard.History`, the call history. `config :phantom_mcp_dashboard, :history,
  capture: true` turns it on. Each node keeps its latest 1,000 calls, or your `:max_entries`.
  `error_messages: true` adds the text of errors, which isn't masked. It never stores values
  declared with `redact: true`, resource URIs, answers to elicitations or the text of
  exceptions. `Phantom.Dashboard.History.DETSStore` keeps it across restarts, or implement
  `Phantom.Dashboard.History.Store`.
- New: options of `runtime_dashboard`. `:runtime_opts` passes the pages options of
  `Phantom.Tools.Runtime`. `:additional_pages` shows pages made for LiveDashboard, and
  `:allow_destructive_actions` lets those offer actions that change something, and lets
  LiveDashboard's details of a process kill it. `:tracing` lets Trace and Call latency trace your
  nodes. Both are off by default.
