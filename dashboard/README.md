# Phantom Runtime Dashboard

A read-only Phoenix LiveView dashboard of your running application, for people.
It shows what [Phantom](https://hexdocs.pm/phantom_mcp)'s runtime tools show an
agent.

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

## License

MIT License.
