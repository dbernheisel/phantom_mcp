# Phantom Runtime Dashboard

A Phoenix LiveView dashboard of your running application, for people.
It shows what [Phantom](https://hexdocs.pm/phantom_mcp)'s runtime tools show an
agent. Its own pages have no actions that change your application, but pages you
add can, such as to kill a process with `allow_destructive_actions: true`.

```elixir
def deps do
  [
    {:phantom_mcp_dashboard, "~> 0.1"}
  ]
end
```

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

> #### Your router must enforce who may open it {: .error}
>
> The dashboard has no login. Anyone who reaches its path sees the inside of
> your running nodes. Check who's asking in the pipeline and in `:on_mount`,
> as the [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
> shows.

## A complete example

The mount above is enough to start. Some pages show more once your application
keeps something for them: errors, metrics and the history of MCP calls.

Keep recent errors and metrics on each node, in your supervision tree:

```elixir
# lib/my_app/application.ex
children = [
  # ...
  Supervisor.child_spec(Phantom.Tools.Runtime.ErrorBuffer, restart: :temporary),
  Supervisor.child_spec(
    {Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry},
    restart: :temporary
  ),
  MyAppWeb.Endpoint
]
```

`MyAppWeb.Telemetry` is the module that Phoenix generates, whose `metrics/0`
lists your `Telemetry.Metrics`. With `restart: :temporary`, a buffer that
crashes stays down and never takes your application with it.

Record MCP calls, if your application has a Phantom MCP router. Nothing is
recorded until you turn it on:

```elixir
# config/config.exs
config :phantom_mcp_dashboard, :history, capture: true
```

Check who's asking when the dashboard's websocket connects, too:

```elixir
# lib/my_app_web/user_auth.ex
def on_mount(:require_staff, _params, session, socket) do
  case MyApp.Accounts.get_user_by_session_token(session["user_token"]) do
    {%{staff?: true}, _inserted_at} -> {:cont, socket}
    _ -> {:halt, Phoenix.LiveView.redirect(socket, to: "/")}
  end
end
```

Then mount it with your metrics, and with any pages you made for
[LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard):

```elixir
# lib/my_app_web/router.ex
scope "/admin" do
  import Phantom.Dashboard.Router

  pipe_through [:browser, :require_staff]

  runtime_dashboard "/runtime",
    on_mount: [{MyAppWeb.UserAuth, :require_staff}],
    # The same module as the MetricsBuffer's.
    runtime_opts: [metrics: MyAppWeb.Telemetry],
    # These need phoenix_live_dashboard in your application.
    additional_pages: [
      checkouts: MyAppWeb.CheckoutsPage,
      migrations: {MyAppWeb.MigrationsPage, repo: MyApp.Repo}
    ]
end
```

The [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
describes each page and what it needs, and `Phantom.Dashboard.Router` has every
option. Some are off until you turn them on, because of what they show or do:
traces, the text of errors, the requests that were turned away, and letting your
additional pages change things. With that last one, whoever may open the
dashboard can also kill any process.

## License

MIT License.
