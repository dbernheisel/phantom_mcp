# Runtime Dashboard

The [Runtime Tools](runtime_tools.md) let an agent look inside your running
application. The Runtime Dashboard shows people the same: Phoenix LiveView
pages, in a package of their own, `phantom_mcp_dashboard`, so that
`phantom_mcp` doesn't depend on LiveView. It doesn't need an MCP router.

It's read-only: it changes nothing in the node it shows.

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

## Nodes

Each page opens on the node that serves it. Pick another connected node, or
all of them, in its header. A node that doesn't answer in time is named on the
page, beside what the others returned. A node must run `phantom_mcp` to be
read.

## A page in your own LiveView

Each page is a LiveComponent that works without the rest of the dashboard:

```elixir
<.live_component module={Phantom.Dashboard.Overview} id="overview" />
```

It keeps its node picker, and takes your application's styles. The LiveView it's
in decides who may see it.

## Reading from code

The dashboard reads through functions you can call too, such as
`Phantom.Tools.Runtime.memory/2`. See
[Reading from code](`m:Phantom.Tools.Runtime#module-reading-from-code`).
