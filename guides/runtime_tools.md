# Runtime Tools

Phantom ships tools that let an agent look inside your running application.
You mount them in your own router, as ordinary tools, and decide who may call
them.

- `Phantom.Tools.Runtime` reads the running system: memory, processes, ETS
  tables, ports, supervision trees and short traces, and evaluates code.
  Its read-only tools are safe to mount in production behind your own
  authorization.
- `Phantom.Tools.Dev` helps while you build: docs and source locations for any
  loaded module, recent logs, and SQL through your Ecto repo. Mount it in
  development only.

| Tool | Reads |
| --- | --- |
| `runtime_memory` | memory by category, counts against their limits, allocators, run queue, uptime |
| `runtime_processes` | processes ranked by memory, reductions or message queue, filtered or grouped |
| `runtime_process` | one process: initial call, stacktrace, links, monitors, ancestors |
| `runtime_ets` | ETS tables with their size and memory |
| `runtime_ports` | ports and sockets with their addresses and I/O counters |
| `runtime_supervisors` | the applications' supervision trees |
| `runtime_trace` | who sends to a process, calls per function, or a process's exits, for a short window |
| `runtime_eval` | evaluates Elixir code on the node |
| `get_docs` | docs for a module or function |
| `get_source_location` | the file and line of a module or function |
| `get_logs` | recent log lines |
| `execute_sql` | runs SQL through an Ecto repo |

## Development

Mount both sets, and keep logs for `get_logs`:

```elixir
defmodule MyApp.MCP.Router do
  use Phantom.Router, name: "MyApp", vsn: "1.0"

  if Mix.env() == :dev do
    tool :get_docs, Phantom.Tools.Dev
    tool :get_source_location, Phantom.Tools.Dev
    tool :get_logs, Phantom.Tools.Dev
    tool :execute_sql, Phantom.Tools.Dev

    tool :runtime_memory, Phantom.Tools.Runtime
    tool :runtime_processes, Phantom.Tools.Runtime
    tool :runtime_process, Phantom.Tools.Runtime
    tool :runtime_ets, Phantom.Tools.Runtime
    tool :runtime_supervisors, Phantom.Tools.Runtime
    tool :runtime_eval, Phantom.Tools.Runtime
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

Each tool brings its own description and schemas, so a bare `tool` line is
enough. `execute_sql` takes the repo as an argument, such as `MyApp.Repo`;
see [Options](#options) to fix it to one.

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

  @runtime_tools ~w[runtime_memory runtime_processes runtime_process runtime_ets
                    runtime_ports runtime_supervisors]

  tool :runtime_memory, Phantom.Tools.Runtime
  tool :runtime_processes, Phantom.Tools.Runtime
  tool :runtime_process, Phantom.Tools.Runtime
  tool :runtime_ets, Phantom.Tools.Runtime
  tool :runtime_ports, Phantom.Tools.Runtime
  tool :runtime_supervisors, Phantom.Tools.Runtime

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
process dictionaries, ETS contents or message contents. Their results are cut
to a size, and say so in `truncated` and `notes`. Collection runs at low
priority with a deadline.

`runtime_trace` is read-only too, but it turns on tracing for up to its
window, one trace at a time per node. Tracing every send or call costs the
node something while it runs. Mount it in production when you'd otherwise
reach for a remote console to trace.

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

Call `MyApp.MCP.Audit.attach()` when your application starts.

## Several nodes

The collecting tools look at the node that serves the request by default. To
look at others, a call names them in `nodes`, or passes `["all"]` for every
connected node. Each row says which node it came from. A node that doesn't
answer in time is listed in `errors`, and the call still returns the other
nodes' rows. `runtime_process` follows the pid to its node. `runtime_trace` and
`runtime_eval` run on the node that serves the request.

## Options

To change a tool's limits, point it at a function of your own that passes
options, and delegate `__phantom_tool__/1` to keep the tool's description and
schemas:

```elixir
defmodule MyApp.MCP.Introspection do
  defdelegate __phantom_tool__(function), to: Phantom.Tools.Runtime

  def runtime_processes(args, session),
    do: Phantom.Tools.Runtime.runtime_processes(args, session, max_rows: 500)

  def runtime_eval(args, session),
    do: Phantom.Tools.Runtime.runtime_eval(args, session, timeout: 5_000)
end
```

```elixir
tool :runtime_processes, MyApp.MCP.Introspection
tool :runtime_eval, MyApp.MCP.Introspection
```

The module must not be the router itself: a router's tools are built while
it compiles, before its own functions exist.

The same works for `Phantom.Tools.Dev`, for example to fix the repo:

```elixir
defmodule MyApp.MCP.DevTools do
  defdelegate __phantom_tool__(function), to: Phantom.Tools.Dev

  def execute_sql(args, session),
    do: Phantom.Tools.Dev.execute_sql(args, session, repo: MyApp.Repo)
end
```

See `Phantom.Tools.Runtime` and `Phantom.Tools.Dev` for every option. A wrapper
is also where to add a check of your own before calling the built-in tool.

## Tools of your own

The built-in tools describe themselves with `__phantom_tool__/1`, and any
module can do the same. It takes the function name and returns the fields of
`Phantom.Tool.build/1`, such as `:description` and `:input_schema`. What the
router declares wins over what the module returns.
