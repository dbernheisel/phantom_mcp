# Tools

Tools are functions the client's model calls. A tool has a name, a
description, an optional `input_schema`, and an optional `output_schema`. If
no `input_schema` is provided, the client will not know to send arguments to
your handler.

## Defining tools

Use a `do` block with `field` declarations to define the input schema. This
generates JSON Schema for clients **and** validates incoming arguments at
dispatch time. See `Phantom.Tool.JSONSchema` for the full type system and
options reference.

```elixir
defmodule MyApp.MCP.Router do
  use Phantom.Router, name: "MyApp", vsn: "1.0"

  tool :create_question, MyApp.MCP,
    description: "Create a question for the provided Study." do
    field :study_id, :integer, required: true,
      description: "The unique identifier for the Study"

    field :label, :string, required: true,
      description: "The title of the Question"

    field :description, :string, required: true, redact: true,
      description: "About one paragraph of detail that defines the question"
  end
end
```

The second argument names the module that implements the tool; without it,
the router implements it. Fields support nested objects, arrays, enums,
pattern matching, custom validators, and more:

```elixir
tool :search_studies, description: "Search for studies" do
  field :query, :string, required: true, redact: true
  field :limit, :integer, default: 10, maximum: 100
  field :status, :string, in: ~w[draft active archived]
  field :tags, {:array, :string}

  field :filters, :map do
    field :category, :string
    field :min_price, :number, minimum: 0
  end
end
```

`redact: true` hides a field's value in what Phantom logs and reports, but not from
your handler. Use it on what can hold a secret or personal data, such as free text. See
[Redacting sensitive arguments](#redacting-sensitive-arguments).

You can also use the map-based `input_schema` option for full control over
the JSON Schema. Clients receive the map as given, so any JSON Schema keyword
works; server-side validation only checks `type`, `required`, `properties`,
`enum`, and `items`.

Instead of the `:description` option, you can describe a tool with a
`@description` attribute above it, which reads better for long descriptions.
It works with or without a `do` block:

```elixir
@description """
Greet someone by name.
"""
tool :greet do
  field :name, :string, required: true, redact: true
end

@description """
Create a question for the provided Study.
"""
tool :create_question, MyApp.MCP,
  input_schema: %{
    required: ~w[study_id label description],
    properties: %{
      study_id: %{type: "integer", description: "The Study ID"},
      label: %{type: "string", description: "The title"},
      description: %{type: "string", description: "The contents"}
    }
  }
```

### Redacting sensitive arguments

Mark a field that holds a secret or personal data, such as a token, a card
number or a person's name, with `redact: true`:

```elixir
tool :connect_account, description: "Connect an account" do
  field :token, :string, required: true, redact: true
  field :region, :string

  field :card, :map do
    field :holder, :string, redact: true
    field :number, :string, redact: true
  end
end
```

Your handler receives the real values, and clients see the same schema as
without the option. Phantom shows `**redacted**` in place of the value in:

- `inspect/1` of the `Phantom.Request`, the `Phantom.Session` that holds it,
  and an event's webhook subscription, so also in logs. An
  [elicitation](elicitation.md)'s answer to a field of the same name is
  redacted too, or the whole answer when its message doesn't name the tool.
- the `params` of the `[:phantom, :dispatch]` telemetry events
- validation errors. When the field's `:validate` function returns an error,
  its text is left out, since it may quote the value. Set the field's
  `:message` to say what's wrong.
- the crash report of the session's process
- an exception the handler raises: its message and other fields, and the
  arguments in the stacktrace. A value it throws and the details of its exit
  reason are left out too. The exception's type and the lines of the stacktrace stay,
  so return `Phantom.Tool.error/1` for a failure the client should read about.

On a field with nested fields, `redact: true` redacts all of them. The option
also works on the fields of an `event` and of a reusable schema, but not in a
map-based `input_schema`. When a client calls a tool the router doesn't have,
all its arguments are redacted.

Some places still show the real value:

- The arguments your handler receives are a plain map. Log
  `session.request` instead of them, and leave the values out of the messages
  and results you write.
- What you pass to `Phantom.Session.elicit/3`. `inspect/1` of the session shows its
  state, and the `[:phantom, :elicitation, :requested]` event has the question's
  message, which the Runtime Dashboard's history can store.
- Phoenix logs each request's parameters. Add the names of your fields to
  [`:filter_parameters`](https://hexdocs.pm/phoenix/Phoenix.Logger.html#module-parameter-filtering):
  `config :phoenix, :filter_parameters, ["password", "token", "holder", "number"]`.
- Telemetry events with a `conn` in their metadata carry the request's body in
  it.
- When an [A2A](a2a.md) client calls the tool, the A2A message and the
  `[:phantom, :a2a, :dispatch]` events hold the arguments as they were sent.

See `Phantom.Tool` for annotations, icons, output schemas, and every response
helper.

## Implementing tools

A handler receives the arguments and the session, and answers either
synchronously or asynchronously.

### Synchronously

Return `{:reply, result, session}`:

```elixir
# If outside of the Router, you'll want to `require Phantom.Tool`.
# If implementing in the router, this will already be required.
require Phantom.Tool, as: Tool

def create_question(%{"study_id" => study_id} = params, session) do
  changeset = MyApp.Question.changeset(%Question{study_id: study_id}, params)

  with {:ok, question} <- MyApp.Repo.insert(changeset),
       {:ok, uri, resource_template} <-
         MyApp.MCP.Router.resource_for(session, :question, id: question.id) do
    {:reply, Tool.resource_link(uri, resource_template), session}
  else
    _ -> {:reply, Tool.error("Invalid parameters"), session}
  end
end
```

### Asynchronously

Return `{:noreply, session}`, and answer later with
`Phantom.Session.respond/2`:

```elixir
require Phantom.Tool, as: Tool
alias Phantom.Session

def create_question(%{"study_id" => study_id} = params, session) do
  Task.async(fn ->
    changeset = MyApp.Question.changeset(%Question{study_id: study_id}, params)

    with {:ok, question} <- MyApp.Repo.insert(changeset),
         {:ok, uri, resource_template} <-
           MyApp.MCP.Router.resource_for(session, :question, id: question.id) do
      Session.respond(session, Tool.resource_link(uri, resource_template))
    else
      _ -> Session.respond(session, Tool.error("Invalid parameters"))
    end
  end)

  {:noreply, session}
end
```

For work that outlives the request, such as a long job run with Oban, answer
with a task instead; see the [Tasks](tasks.md) guide.

## Limiting tools per session

By default every tool is listed and callable. To limit them, for example by
the user's plan, call `Phantom.Session.allow_tools/2` in
`c:Phantom.Router.connect/2`. See the [Authentication](authentication.md)
guide.

## Adding tools at runtime

Tools defined with `tool` are compiled into the router. To add one while the
application runs, use `Phantom.Cache.add_tool/2`; Phantom notifies clients
with `notifications/tools/list_changed`.
