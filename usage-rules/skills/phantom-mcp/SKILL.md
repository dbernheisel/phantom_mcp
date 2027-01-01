---
name: phantom-mcp
description: "Build MCP servers in Elixir with phantom_mcp. Use when a file has `use Phantom.Router`, `Phantom.Plug`, `Phantom.Stdio`, `Phantom.Session`, `Phantom.Tool`, `Phantom.Elicit` or `Phantom.Test`, or when adding or testing MCP tools, prompts, resources, authentication or elicitation in an Elixir or Phoenix application that depends on phantom_mcp."
---

# Phantom MCP

Phantom serves the Model Context Protocol (MCP) from an Elixir application. You
define tools, prompts and resources in a router module, and serve that router over
HTTP with `Phantom.Plug` or over stdio with `Phantom.Stdio`.

- Don't write JSON-RPC, SSE or session handling by hand. Phantom does it.
- Don't confuse the MCP router (`use Phantom.Router`) with the Phoenix router that
  forwards to it. They are two modules.
- Add `:phantom_mcp` to `import_deps` in `.formatter.exs`, so the macros format
  without parentheses.

## Router

```elixir
defmodule MyApp.MCP.Router do
  use Phantom.Router,
    name: "MyApp",
    vsn: "1.0",
    instructions: "Search and edit the user's studies"

  alias Phantom.Session

  def connect(session, %Plug.Conn{} = conn) do
    case MyApp.Auth.verify_bearer(conn) do
      {:ok, user} ->
        {:ok, session |> Session.put_principal("user:#{user.id}") |> Session.assign(user: user)}

      :error ->
        {:unauthorized, %{method: "Bearer"}}
    end
  end

  tool :search_studies, description: "Search the user's studies by title" do
    field :query, :string, required: true, redact: true
    field :limit, :integer, default: 10, minimum: 1, maximum: 100
    field :status, :string, in: ~w[draft active archived]
  end

  def search_studies(%{"query" => query, "limit" => limit}, session) do
    studies = MyApp.Studies.search(session.assigns.user, query, limit)
    {:reply, Phantom.Tool.structured(%{studies: studies}), session}
  end
end
```

- **Without `connect/2`, everyone who can reach the server may use all of it.** Define
  it unless the server is meant to be open. It runs on every HTTP request.
- Over stdio, the second argument of `connect/2` isn't a `Plug.Conn`. Add a clause for
  it if you serve both.
- Call `Phantom.Session.put_principal/2` with a string that identifies the user.
  Without it, Phantom can't tell two users apart.
- `connect/2` returns `{:ok, session}`, `{:unauthorized, map_or_string}`,
  `{:forbidden, message}`, `{:not_found, message}` or `{:error, reason}`.
- Limit what a session may use with `Phantom.Session.allow_tools/2`,
  `Phantom.Session.allow_prompts/2` and `Phantom.Session.allow_resource_templates/2`.
  They take names as strings: `Session.allow_tools(session, ~w[search_studies])`.
- An allow-list says which tools a user may call, not which records they may see. Check
  in the handler that the record belongs to `session.assigns.user`.

## Serving it

In Phoenix, and with `"text/event-stream" => ["sse"]` in `config :mime, :types`:

```elixir
pipeline :mcp do
  plug :accepts, ["json", "sse"]

  plug Plug.Parsers,
    parsers: [{:json, length: 1_000_000}],
    pass: ["application/json"],
    json_decoder: JSON
end

scope "/mcp" do
  pipe_through :mcp
  forward "/", Phantom.Plug, router: MyApp.MCP.Router
end
```

- Don't put the `:browser` pipeline in front of it: CSRF protection rejects MCP clients.
- Never set `validate_origin: false`, not in development either. It lets any website
  call the server from a visitor's browser. List the sites you trust in `:origins`.
  `origins: :all` has the same effect, so use it only for a public server whose
  `connect/2` requires a token from the `Authorization` header, never from a cookie.
  Clients that aren't browsers need neither.
- For a local client without HTTP, add `{Phantom.Stdio, router: MyApp.MCP.Router}` to
  your supervision tree. Never print to stdout then, such as with `IO.puts/1` or
  `dbg/1`: it breaks the protocol.

## Handlers

A handler is a function of two arguments, named after the tool, prompt or resource. It's
in the router, or in the module you name: `tool :search_studies, MyApp.MCP.Studies, ...`.

- Arguments are a map with **string keys**. Match `%{"query" => query}`, never
  `%{query: query}`. An optional field without a default is absent when it isn't sent.
- Return the session in every result:
  - `{:reply, result, session}` answers now.
  - `{:noreply, session}` answers later, from any process, with
    `Phantom.Session.respond/2`.
  - `{:error, error, session}` is a protocol error, with an error from `Phantom.Request`
    such as `Phantom.Request.invalid_params/0`.
- When a tool fails in a way the model can act on, such as a record that isn't there,
  return `{:reply, Phantom.Tool.error("No such study"), session}`. Don't raise.
- Read the user from `session.assigns`, never from the arguments, which the model writes.

## Tools

- Define arguments with `field` in a `do` block. Phantom validates them before it calls
  the handler, so don't check types or required fields again. A map in `:input_schema`
  gets much less validation.
- Field types are `:string`, `:integer`, `:number`, `:boolean`, `{:array, type}`, `:map`
  with a `do` block, or a module with `use Phantom.Tool.JSONSchema`. There is no `:atom`,
  `:date` or `:enum`: use a `:string` with `in:` or `pattern:`.
- `redact: true` hides a field's value in what Phantom logs and reports. Set it on
  secrets and personal data. The handler still gets the real value, so don't log it or
  copy it into results, questions or `session.state`. Phoenix logs parameters itself: add
  the field's name to `config :phoenix, :filter_parameters` too.
- Write the `:description` for the model that picks the tool: what it does and when to
  use it. Describe the fields too.
- Set `read_only: true` on a tool that changes nothing, and `destructive: true` on one
  that deletes or overwrites. They are hints for the client and enforce nothing.

Results, with `require Phantom.Tool, as: Tool` outside the router:

| Result | Function |
| --- | --- |
| Text | `Tool.text("Done")` |
| Data | `Tool.structured(%{id: 1})` |
| An error the model reads | `Tool.error("No such study")` |
| An image or audio, from its bytes | `Tool.image(bytes, mime_type: "image/png")`, `Tool.audio(bytes, mime_type: "audio/wav")` |
| A link to a resource | `Tool.resource_link(uri, resource_template)` |

Don't Base64-encode the bytes: Phantom does.

## Answering later

```elixir
def export(%{"id" => id}, session) do
  Task.Supervisor.start_child(MyApp.TaskSupervisor, fn ->
    Phantom.Session.notify_progress(session, 1, 2, "Exporting")

    result =
      case MyApp.Studies.export(session.assigns.user, id) do
        {:ok, text} -> Phantom.Tool.text(text)
        {:error, _reason} -> Phantom.Tool.error("The export failed")
      end

    Phantom.Session.respond(session, result)
  end)

  {:noreply, session}
end
```

- Over HTTP, the request ends after 30 seconds in which nothing is sent, and an answer
  after that is dropped. Raise `:session_timeout` of `Phantom.Plug` for slower work.
  Progress also keeps the request open, but under MCP `2026-07-28` only when the client
  sent a progress token.
- Answer in every case, also when the work fails or raises, or the client waits until the
  timeout.
- Don't keep `session` or `session.pid` for after the response. They belong to one request.
- For work that takes minutes or must survive a deploy, use the
  [Tasks](https://hexdocs.pm/phantom_mcp/tasks.html) extension.
- `Phantom.Session.respond/2` wants a whole response. For a resource, wrap the content:
  `Session.respond(session, Resource.response(Resource.text(text)))`.

## Resources

```elixir
@description "Read a study as Markdown"
resource "myapp:///studies/:study_id", :study, mime_type: "text/markdown"

def study(%{"study_id" => id}, session) do
  case MyApp.Studies.fetch(session.assigns.user, id) do
    {:ok, study} -> {:reply, Phantom.Resource.text(study.markdown), session}
    :error -> {:reply, nil, session}
  end
end
```

- The parts of the URI such as `:study_id` are always strings. `{:reply, nil, session}`
  says there's no such resource.
- Build URIs with the router, not by hand:
  `{:ok, uri} = MyApp.MCP.Router.resource_uri(:study, study_id: 1)`.
- `resources/list` answers with an error until you define `list_resources/2`. Templates are
  listed without it.
- Everyone who can read a template may subscribe to its resources. For data of one user,
  define `authorize_resource_subscriptions/2`.
- When a resource changes, call `Phantom.Tracker.notify_resources_updated/1` with its URIs.

## Prompts

```elixir
@description "Review a study and point out gaps"
prompt :review_study,
  arguments: [%{name: "study_id", description: "The study to review", required: true}]

def review_study(%{"study_id" => id}, session) do
  {:reply,
   Phantom.Prompt.response(
     user: Phantom.Prompt.text("Review study #{id} and point out missing questions.")
   ), session}
end
```

Prompts take a list in `:arguments`, not `field`. Roles are `:user` and `:assistant`.

## Asking the user

Ask with `Phantom.Session.elicit/3` and `:state`. Phantom runs the handler again with the
answer in its arguments and your state in `session.state`:

```elixir
tool :delete_study, description: "Delete a study, after the user confirms", destructive: true do
  field :id, :integer, required: true
end

# Declined or cancelled. This clause comes first.
def delete_study(%{"action" => _}, %{state: %{step: :confirm}} = session),
  do: {:reply, Phantom.Tool.text("Cancelled"), session}

def delete_study(%{"confirm" => "yes"}, %{state: %{step: :confirm, id: id}} = session) do
  :ok = MyApp.Studies.delete(session.assigns.user, id)
  {:reply, Phantom.Tool.text("Deleted"), session}
end

def delete_study(_params, %{state: %{step: :confirm}} = session),
  do: {:reply, Phantom.Tool.text("Cancelled"), session}

# The model may not answer for the user.
def delete_study(%{"confirm" => _}, session),
  do: {:reply, Phantom.Tool.error("Don't send confirm: the user is asked"), session}

def delete_study(%{"id" => id}, session) do
  {:noreply,
   Phantom.Session.elicit(
     session,
     Phantom.Elicit.form(%{
       message: "Delete study #{id}?",
       requested_schema: [
         %{name: "confirm", type: :enum, enum: ["yes", "no"], required: true}
       ]
     }),
     state: %{step: :confirm, id: id}
   )}
end
```

- **Refuse a question's fields in the first call, and handle `%{"action" => _}` before any
  clause that acts.** Phantom merges the answer into the model's own arguments. When the
  user declines, or the client's answer is empty, a `confirm` that the model sent is
  still there.
- **Match `session.state` in the clause that acts.** Without it, a client skips the
  question by sending `confirm` itself.
- Give a question's fields other names than the tool's own fields, and never call a field
  of the tool `action`.
- The router needs `:secret_key_base` and `:request_state_salt` in `use Phantom.Router`,
  the same on every node. Read the key at runtime:
  `secret_key_base: {MyAppWeb.Endpoint, :config, [:secret_key_base]}`.
- Never ask for a password or a token in a form. Send the user to a page with
  `Phantom.Elicit.url/1`.
- Not every client can ask. See the
  [Elicitation](https://hexdocs.pm/phantom_mcp/elicitation.html) guide.

## Testing

Test handlers with `Phantom.Test`, which needs no HTTP server:

```elixir
defmodule MyApp.MCP.RouterTest do
  use ExUnit.Case, async: true
  import Phantom.Test

  setup do
    Phantom.Test.start(router: MyApp.MCP.Router)
    {:ok, session: build_session(MyApp.MCP.Router, assigns: %{user: %{id: 1}})}
  end

  test "rejects a search without a query", %{session: session} do
    session
    |> call_tool(:search_studies, %{})
    |> assert_jsonrpc_error(code: -32602)
  end
end
```

`build_session/2` doesn't run `connect/2`. Test that over HTTP, with `Plug.Test` or
`Phoenix.ConnTest`.

## Development tools

`mount_dev_tools` and `mount_runtime_tools` let an agent read logs, run SQL and code, and
inspect the running system. They authorize nobody, so mount them in development only:

```elixir
if Mix.env() == :dev do
  mount_dev_tools repo: MyApp.Repo
  mount_runtime_tools()
end
```

## More

Read the guide before you use one of these, and don't guess their API:
[Authentication](https://hexdocs.pm/phantom_mcp/authentication.html),
[Tasks](https://hexdocs.pm/phantom_mcp/tasks.html),
[Skills](https://hexdocs.pm/phantom_mcp/skills.html),
[Events](https://hexdocs.pm/phantom_mcp/events.html),
[MCP Apps](https://hexdocs.pm/phantom_mcp/mcp_apps.html),
[A2A agents](https://hexdocs.pm/phantom_mcp/a2a.html) and
[Deployment](https://hexdocs.pm/phantom_mcp/deployment.html).
