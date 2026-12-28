## Unreleased

- New: `runtime_dashboard`, a router macro that mounts the Runtime Dashboard,
  with a sidebar, a node picker, and the Overview page. The host's router must
  enforce who may open it.
- New: `Phantom.Dashboard.History`, a bounded history of MCP calls on each node.
  `Phantom.Dashboard.History.ETSStore`, the default, keeps the latest 1,000
  entries in memory, and `Phantom.Dashboard.History.DETSStore` also keeps them
  in a file across restarts. When the file's folder doesn't exist, the store
  creates it so that only the application's user can enter it. It doesn't change a
  folder that exists, and logs a warning when other users have access to it.
- New: `config :phantom_mcp_dashboard, :history, capture: true` records each tool,
  prompt and resource call in the history, with its duration, outcome, client, trace
  ID and span ID, and also the states of tasks, elicitations, A2A requests and A2A
  pushes. It's off by default. Values declared with `redact: true`, resource URIs,
  answers to elicitations and the text of exceptions are never stored. See
  `Phantom.Dashboard.History`.
- New: the Calls page, from the history: each tool, prompt and resource called, with
  how often it fails, how, and its p50, p95 and p99, and the latest failures with
  their masked request and stack trace.
- New: the Clients page, with who connects by name, version and protocol version, how many
  live sessions and calls each has, and how often those fail.
- Removed: the Sessions page, which listed live sessions. Only clients on protocol versions
  older than `2026-07-28` keep one. Clients still has how many each client has.
- New: the Registry page, with the tools, prompts and resources each MCP router has now,
  on which nodes, whether the running application added them, how often each was called
  and when last, and the names called that no router has.
- New: the Tasks page, with the tasks that tools started, by the state a client was last
  told, which ones are stuck, and the questions waiting on a client or no longer waiting,
  with how each ended.
- New: the A2A page, with what other agents ask of yours, how often each method fails and
  how long it takes, the updates pushed to each webhook that were delivered, given up on
  or dropped, and the latest pushes that failed.
- New: the Auth failures page, with the requests that were turned away, by reason, and the
  origins that were refused. It's off, and nothing is recorded for it, until you configure
  `auth_failures: true` beside `capture: true`. A token or another header is never stored.
- New: the Session trace page, with the requests of one session, or with one trace ID, in
  order over all nodes, as a table or a diagram. Calls and Tasks link to it. It
  shows only the end of a session's ID, and says which trace IDs Phantom made itself. It reads
  the history only, and finds a `2026-07-28` client's calls by the `mcp-session-id` it sends.
- New: an entry of `Phantom.Dashboard.History` has `:mcp_session_id`, the header that a client on
  `2026-07-28` sent, or `nil`. When it's there, it's the `:session_id` too.
- New: `runtime_dashboard` takes `allow_destructive_actions: true`, as `live_dashboard` does, for
  the pages in `:additional_pages` to offer what changes something. It's off by default.
- New: the Calls page can count one caller's calls: a principal, as
  `Phantom.Session.put_principal/2` sets it, with one client. Session trace shows them in order,
  which ties together the calls of a client on `2026-07-28`. An entry of
  `Phantom.Dashboard.History` has the `:principal`, which `list/1` and `counts/1` filter by. A
  `Phantom.Dashboard.History.Store` of your own gets that filter too.
- New: `error_messages: true` beside `capture: true` records the text of a tool's error or a
  JSON-RPC error, which Calls and Session trace then show. It's off by default, as nothing in it
  is masked.
- New: `Phantom.Dashboard.History.list(kind: :request)` has the other requests of a client,
  such as `tools/list`, without their params, and `list(kind: :auth_failure)` the ones that
  were turned away. A `Phantom.Dashboard.History.Store` gets both in `record/2`, marked with
  their `:kind`. Keep each kind to a bound of its own, so they never push a call out, and
  leave them out of `list/2` and `counts/2` unless the filters ask for them.
- New: `Phantom.Dashboard.History.tasks/0` and `record_task/1`. The history has one record
  for each task, updated each time Phantom sends its state, also when a client polls it.
  A `Phantom.Dashboard.History.Store` implements `update_task/3` and `tasks/1` for it.
- New: the System, OS and Errors pages. OS says how to add `os_mon` when it
  isn't running, and is dimmed in the sidebar.
- New: every page has Refresh, says when it was read, and names the nodes that
  didn't answer. The dashboard keeps the node picked from page to page.
- New: Overview shows the versions, how memory changes over 5 seconds, and on
  request the allocators.
- New: Overview shows the uptime, and how many processes, ports, atoms and ETS tables a node
  has, each with its limit and the percentage of it.
- New: the `:runtime_opts` option of `runtime_dashboard`, and `runtime_opts` on
  each page, read with options of `Phantom.Tools.Runtime`, such as `:timeout`
  or `:env_keys`.
- New: the Processes, Supervisors, ETS and Ports pages. A process with a
  registered name is shown on every node side by side, with its health on each.
- New: a port on the Ports page opens in detail: its traffic, socket options, memory, OS
  process, links and monitors, and for a TLS connection its protocol, cipher and the subject
  of the peer's certificate. Its owner and links lead to their processes.
- New: **Measure traffic** on the Ports page shows the bytes in and out per second of each
  port and socket, with the most in first, and sorts by them.
- New: the DB pool page draws each pool as a box, with a square for each connection, filled
  while it's checked out, and the callers that wait for one in a queue outside it.
- New: a table on the ETS page opens in detail, with the processes around it: its owner, its
  heir, those that have it fixed, and those linked to its owner. They lead to their pages.
- New: each running process on the Supervisors page leads to its page, in the table and in the
  map.
- New: a process on the Processes page links to its group leader, its supervisor, and each
  process and port that it's linked to, that it monitors, or that monitors it, in a list and
  in the map. The map draws each of the first 250 of each kind, and
  tells those that are linked from those that only monitor or are monitored.
- New: a LiveView on the Phoenix page links to the Processes page, which then lists only
  the processes that run it.
- New: Processes shows each process's heap size, and sorts by it.
- New: Processes sorts by messages waiting, memory, heap size and reductions in both
  directions, before it cuts the list to 100. The first pick of a column sorts it ascending,
  and the next one descending. It still opens with the most messages waiting first.
- New: ETS, Ports, Registry and Errors sort by each of their columns in the same way, before
  they cut their rows. Registry has a Router column in place of a group for each router, and
  sorts over all of them, and **Called, but not here** on its own. Each page still opens in
  the order it had, and its header marks it.
- New: Calls, Clients, Tasks, A2A, Auth failures and Session trace sort by each of their
  columns in the same way, each table on its own, before they cut their rows. Session trace
  sorts all of a session's calls, and not only the 20 it shows. Each page still opens in the
  order it had. A2A's webhooks have a **Lost** column, and the questions no longer waiting on
  Tasks an **Ended** one, for the order they open in.
- New: Overview's allocators, System, OS, Supervisors, Call latency, Metrics, Trace, Phoenix,
  DB stats and Oban sort by each of their columns in the same way. Supervisors keeps its tree
  and sorts the children below each supervisor. Phoenix, DB stats, Oban, Metrics, Trace and
  Call latency read up to 5,000 rows and sort them before they show the first 100. Each page
  still opens in the order it had, and its header or a line above it says which. A table of
  one row on these pages has nothing to pick.
- New: every page writes a duration of a minute or more in its two largest units, such as
  `34m 46s`, `2h 10m` or `2d 3h`. Below an hour, an age and the uptime leave out the
  seconds: `34m`. In a table, the numbers of durations and sizes end at the same place,
  whatever their units.
- Fix: Supervisors shows a supervisor that doesn't answer with its error, beside the rest of
  the tree. One such supervisor left its node with only a timeout.
- New: maps on Processes and Supervisors, drawn by Pele, which the dashboard
  serves itself and loads with the first map.
- New: the Phoenix, DB pool, DB stats and Oban pages. A page whose library the
  application doesn't have is dimmed in the sidebar and says what to add. DB
  stats has a picker of the Ecto repos that run on the node, or of only those in
  the `:repo` of `:runtime_opts`, and says which one it asked. It leaves out the
  SQL of statements unless `:runtime_opts` has `sql_text: true`, and highlights
  it in an application that has [Lumis](https://lumis.sh). Oban shows each queue's throughput, failures, and
  run and wait times in an application that has
  [Oban Met](https://hexdocs.pm/oban_met).
- New: the Call latency, Metrics and Trace pages. Metrics is dimmed
  until `:runtime_opts` names your `Telemetry.Metrics` in `:metrics` and a
  `Phantom.Tools.Runtime.MetricsBuffer` for them is in your supervision tree. Call
  latency and Trace start a trace only when their button is picked, one at a
  time on a node.
- New: the dashboard opens on Worth a look, which lists what needs someone on any
  node, worst first, such as a node that doesn't answer or a process with
  messages piling up. The sidebar has their number. The rules are fixed. See the
  [Runtime Dashboard](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html#worth-a-look)
  guide.
- New: the `:additional_pages` option of `runtime_dashboard` shows pages made
  for LiveDashboard beside the dashboard's own. The application must depend on
  `phoenix_live_dashboard`.
