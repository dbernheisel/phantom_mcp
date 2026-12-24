defmodule Phantom.DashboardTest.MCPRouter do
  use Phantom.Router,
    name: "Captured",
    vsn: "1.0",
    secret_key_base: "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption",
    request_state_salt: "phantom test salt",
    a2a: [allow_private_push_urls: true, push_retry_backoff: [0]]

  alias Phantom.Elicit
  alias Phantom.Prompt
  alias Phantom.Resource
  alias Phantom.Session
  alias Phantom.Tasks
  alias Phantom.Tool

  @created_at ~U[2026-12-23 10:30:00Z]

  @form Elicit.form(%{
          message: "Which color?",
          requested_schema: [
            %{name: "color", type: :string, required: true},
            %{name: "count", type: :integer, required: false}
          ]
        })

  @url Elicit.url(%{
         message: "Sign in",
         url: "https://login.example.com/oauth?token=url_s3cret",
         elicitation_id: "flow-1"
       })

  agent("assistant", Phantom.DashboardTest.MCPAgent)

  tool(:slow_error, description: "Fails slowly")
  tool(:start_task, description: "Answers with a task")
  tool(:hang, description: "Never answers")
  tool(:throws, description: "Throws")
  tool(:ask, description: "Waits for a form")
  tool(:ask_briefly, description: "Waits for a form, but not for long")
  tool(:ask_url, description: "Waits for a URL")
  tool(:ask_badly, description: "Waits for a form, and raises with the answer")
  tool(:ask_and_forget, description: "Asks from a task, trims the history, and raises")
  tool(:misspelled, description: "Raises with the session's assigns")
  tool(:mismatched, description: "Raises with the request's params")
  tool(:reenter_badly, description: "Asks, runs again, and raises with the answer")

  @description "Echoes"
  tool :echo do
    field(:text, :string)
  end

  @description "Raises with what it was given"
  tool :boom do
    field(:text, :string)
  end

  @description "Has a secret"
  tool :secret do
    field(:token, :string, redact: true)
    field(:region, :string)
  end

  @description "Raises with its secret"
  tool :secret_boom do
    field(:token, :string, redact: true)
    field(:region, :string)
  end

  @description "A greeting"
  prompt(:greet, arguments: [])

  @description "An order"
  resource("myapp://orders/:id", :order, mime_type: "text/plain")

  @description "An order that can't be read"
  resource("myapp://broken/:id", :broken, mime_type: "text/plain")

  def connect(session, _auth), do: {:ok, Session.assign(session, :api_token, "assign_s3cret")}

  def echo(_params, session), do: {:reply, Tool.text("ok"), session}

  def slow_error(_params, session) do
    Process.sleep(200)
    {:reply, Tool.error("failed"), session}
  end

  def start_task(_params, session), do: {:reply, task("task-1"), session}
  def hang(_params, session), do: {:noreply, session}
  def throws(_params, _session), do: throw("thrown_s3cret")
  def boom(%{"text" => text}, _session), do: raise("can't use #{text}")
  def secret(_params, session), do: {:reply, Tool.text("ok"), session}
  def secret_boom(%{"token" => token}, _session), do: String.to_existing_atom("no #{token}")

  def ask(_params, session), do: answered(Session.elicit(session, @form, await: true), session)

  def ask_briefly(_params, session),
    do: answered(Session.elicit(session, @form, await: true, timeout: 20), session)

  def ask_url(_params, session), do: answered(Session.elicit(session, @url, await: true), session)

  def ask_badly(_params, session) do
    {:ok, answer} = Session.elicit(session, @form, await: true)
    raise "can't use #{inspect(answer)}"
  end

  def ask_and_forget(_params, session) do
    {:ok, answer} =
      Task.await(Task.async(fn -> Session.elicit(session, @form, await: true) end), :infinity)

    Phantom.Dashboard.History.trim(0)
    raise "can't use #{inspect(answer)}"
  end

  def misspelled(_params, session), do: Map.fetch!(session.assigns, :api_tokn)

  def mismatched(_params, session) do
    %{"nope" => nope} = Function.identity(session.request.params)
    {:reply, Tool.text(nope), session}
  end

  def reenter_badly(params, %Session{state: :asked}), do: raise("can't use #{inspect(params)}")

  def reenter_badly(_params, session),
    do: {:noreply, Session.elicit(session, @form, state: :asked)}

  def greet(_params, session),
    do: {:reply, Prompt.response([user: Prompt.text("hi")], session.request.spec), session}

  def order(_params, session) do
    text = Resource.text("an order", uri: "myapp://x", mime_type: "text/plain")
    {:reply, text, session}
  end

  def broken(%{"id" => id}, _session), do: raise("can't read #{id}")

  def get_task(id, _session), do: {:ok, task(id)}

  defp task(id), do: Tasks.new(id: id, status: :working, created_at: @created_at)
  defp answered(answer, session), do: {:reply, Tool.text(inspect(answer)), session}
end
