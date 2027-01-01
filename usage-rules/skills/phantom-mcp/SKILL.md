---
name: phantom-mcp
description: "Build MCP servers in Elixir with phantom_mcp. Use when a file has `use Phantom.Router`, `Phantom.Plug`, `Phantom.Stdio`, `Phantom.Session`, `Phantom.Tool`, `Phantom.Elicit` or `Phantom.Test`, or when adding or testing MCP tools, prompts, resources, authentication or elicitation in an Elixir or Phoenix application that depends on phantom_mcp."
---

# Phantom MCP

An index to the documentation of `phantom_mcp`. Read the guide for your task before you
write code, and don't guess the API: the protocol and Phantom both change often.

## Where to look

The guides are Markdown files in `deps/phantom_mcp/guides/`, and match the installed
version. In an umbrella, `deps/` is at its root. If a guide isn't there, read
`https://hexdocs.pm/phantom_mcp/<guide>.html`.

| Task | Guide |
| --- | --- |
| Install Phantom, define a router, serve it over HTTP or stdio | `getting_started.md` |
| Define tools and their fields, answer now or later, redact arguments | `tools.md` |
| Serve data by URI, list it, complete path params, notify subscribers | `resources.md` |
| Offer prompts and complete their arguments | `prompts.md` |
| Check who's calling in `connect/2`, and limit what they may use | `authentication.md` |
| Let machines sign in with OAuth client credentials | `oauth_client_credentials.md` |
| Ask the user something, or send them to a page, in the middle of a call | `elicitation.md` |
| Test tools, prompts, resources and elicitation | `testing.md` |
| Run long work that outlives the request, such as with Oban | `tasks.md` |
| Publish skills to MCP clients | `skills.md` |
| Push events to clients, with streams or webhooks | `events.md` |
| Show HTML interfaces in the client | `mcp_apps.md` |
| Serve or call A2A agents | `a2a.md` |
| Run behind a load balancer or on several nodes, cache, trace | `deployment.md` |
| See which MCP methods and versions are supported | `protocol_support.md` |
| Let an agent inspect the running application, in development | `runtime_tools.md` |
| Show the running application to people, in LiveView | `runtime_dashboard.md` |

For options and return values, read the docs of the module in `deps/phantom_mcp/lib/phantom/`:

| Module | File |
| --- | --- |
| `Phantom.Router`: macros, callbacks, telemetry | `router.ex` |
| `Phantom.Plug`: HTTP options, origins, timeouts | `plug.ex` |
| `Phantom.Stdio`: stdio, escripts, logging | `stdio.ex` |
| `Phantom.Session`: assigns, allow-lists, `respond/2`, `elicit/3`, progress | `session.ex` |
| `Phantom.Tool`, `Phantom.Resource`, `Phantom.Prompt`: results | `tool.ex`, `resource.ex`, `prompt.ex` |
| `Phantom.Tool.JSONSchema`: field types and options | `tool_json_schema.ex` |
| `Phantom.Elicit`: forms and URLs | `elicit.ex` |
| `Phantom.Test`: every assertion | `test.ex` |

`deps/phantom_mcp/CHANGELOG.md` says what changed when you upgrade.

## Check before you finish

These are easy to miss, and the code works without them:

- [ ] The router defines `connect/2`. Without it, everyone who can reach the server may use
      all of it. See `authentication.md`.
- [ ] `connect/2` calls `Phantom.Session.put_principal/2`, so that Phantom can tell users
      apart.
- [ ] Handlers take the user from `session.assigns`, never from the arguments, and check
      that a record is theirs. Allow-lists limit tools, not records.
- [ ] `Phantom.Plug` doesn't have `validate_origin: false`. `origins: :all` is only for a
      public server that requires a token from the `Authorization` header, never a cookie.
- [ ] Fields that hold secrets or personal data have `redact: true`, and are in Phoenix's
      `:filter_parameters`. See `tools.md`.
- [ ] A handler that returns `{:noreply, session}` answers in every case, also on failure,
      and before the `:session_timeout` of `Phantom.Plug`, 30 seconds by default.
- [ ] After `Phantom.Session.elicit/3` with `:state`, the clause that acts matches
      `session.state`, and the tool doesn't declare `action` or a field that the question
      asks for. See `elicitation.md`.
- [ ] `mount_dev_tools` and `mount_runtime_tools` are inside `if Mix.env() == :dev`.
- [ ] Nothing prints to stdout when `Phantom.Stdio` serves the router.
