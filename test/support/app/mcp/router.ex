defmodule Test.MCP.Router do
  @base "test/support/fixtures"

  @instructions """
  A test MCP server for the purpose of end-to-end tests.
  Please call all available tools, prompts, and resources.
  """

  use Phantom.Router,
    name: "Test",
    vsn: "1.0",
    instructions: @instructions,
    secret_key_base: "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption",
    request_state_salt: "phantom test salt",
    icons: [
      %{
        src: {Phoenix.VerifiedRoutes, :static_url, [Test.Endpoint, "/images/test-icon.png"]},
        mime_type: "image/png",
        sizes: ["48x48"]
      },
      %{
        src: {Phoenix.VerifiedRoutes, :static_url, [Test.Endpoint, "/images/test-icon-dark.svg"]},
        mime_type: "image/svg+xml",
        theme: "dark"
      }
    ],
    website_url: {Test.Endpoint, :url, []},
    events: [allow_private_webhook_urls: true]

  alias Phantom.Session
  require Phantom.Tool, as: Tool
  require Phantom.Prompt, as: Prompt
  require Phantom.Resource, as: Resource

  @description "A sample interactive MCP App exercising all CSP and permission options."
  tool :sample_app, app: Test.MCP.SampleApp

  @description "Minimal app with no plugs, no CSP, no mount override."
  tool :minimal_app, app: Test.MCP.MinimalApp

  def sample_app(_params, session), do: {:reply, Tool.text("Opened sample app"), session}
  def minimal_app(_params, session), do: {:reply, Tool.text("Opened minimal app"), session}

  @description "Emitted by tests, on any node."
  event("test.pinged", emit_only: true)

  @description "Delivered by webhook, from any node."
  event("test.hooked", emit_only: true, delivery: [:webhook])

  # With `Test.SessionStore` running (as `start.exs` does), sessions are
  # remembered across restarts the way an app would, and unknown or deleted
  # ones are answered with 404 so the client initializes again.
  def connect(session, %Plug.Conn{} = conn) do
    # Handlers cannot see request headers, so keep the SEP-2243 ones for
    # `header_echo_tool`.
    session =
      Session.assign(session,
        mcp_param_headers:
          for({"mcp-param-" <> _ = name, value} <- conn.req_headers, into: %{}, do: {name, value})
      )

    if Test.SessionStore.running?(), do: restore_session(session, conn), else: {:ok, session}
  end

  def connect(session, _context), do: {:ok, session}

  def get_task("task-" <> _ = id, _session),
    do: {:ok, Phantom.Tasks.new(id: id, status: :working, created_at: ~U[2025-11-25 10:30:00Z])}

  def get_task(_id, _session), do: {:error, :not_found}

  def terminate(session) do
    if Test.SessionStore.running?(), do: Test.SessionStore.delete(session.id)
    {:ok, session}
  end

  defp restore_session(session, conn) do
    method =
      case conn.body_params do
        %{"method" => method} -> method
        _unparsed_or_none -> nil
      end

    case {method, Plug.Conn.get_req_header(conn, "mcp-session-id")} do
      {"initialize", _} ->
        Test.SessionStore.put(session.id, conn.body_params["params"])
        {:ok, session}

      # Requests without a session (MCP 2026-07-28) carry what they need.
      {_method, []} ->
        {:ok, session}

      {_method, [_session_id | _]} ->
        case Test.SessionStore.get(session.id) do
          nil -> {:not_found, "Session not found"}
          params -> {:ok, restored_session(session, params)}
        end
    end
  end

  defp restored_session(session, params) do
    capabilities = params["capabilities"] || %{}

    %{
      session
      | client_info: params["clientInfo"],
        client_capabilities: %{
          roots: capabilities["roots"],
          sampling: capabilities["sampling"],
          elicitation: capabilities["elicitation"],
          ui: get_in(capabilities, ["extensions", "io.modelcontextprotocol/ui"]) || false
        }
    }
  end

  def list_resources(cursor, session) do
    {:ok, uri1, _spec} = resource_for(session, :binary_resource, id: "foo")
    {:ok, uri2, spec} = resource_for(session, :binary_resource, id: "bar")

    binary_resources = [
      Resource.resource_link(uri1, spec, name: "Binary Foo"),
      Resource.resource_link(uri2, spec, name: "Binary Bar")
    ]

    cursor =
      if cursor do
        # Don't copy this example. Use Phoenix.Token.verify instead
        cursor
        |> Base.decode64!()
        |> :erlang.binary_to_term()
        |> Keyword.fetch!(:offset)
      else
        0
      end

    resource_links =
      binary_resources ++
        Enum.map(3..1000, fn i ->
          {:ok, uri, spec} = resource_for(session, :text_resource, id: i)
          Resource.resource_link(uri, spec, name: "Resource #{i}")
        end)

    {_before_cursor, after_cursor} =
      resource_links |> Enum.with_index() |> Enum.split_while(fn {_, i} -> i < cursor end)

    {page, rest} = Enum.split(after_cursor, 100)
    page = Enum.map(page, &elem(&1, 0))

    case rest do
      [{next, _} | _] ->
        next_cursor = [offset: next] |> :erlang.term_to_binary() |> Base.encode64()
        {:reply, Resource.list(page, next_cursor), session}

      [] ->
        {:reply, Resource.list(page, nil), session}
    end
  end

  tool :validated_echo_tool, description: "Echo with validation" do
    field :message, :string, required: true
    field :count, :integer, default: 1
    field :tags, {:array, :string}
  end

  tool :validated_nested_tool, description: "Nested validation tool" do
    field :query, :string, required: true

    field :filters, :map do
      field :category, :string
      field :min_price, :number
    end
  end

  tool :validated_custom_tool, description: "Custom validator tool" do
    field :query, :string,
      required: true,
      validate: fn value ->
        if String.length(value) >= 3, do: :ok, else: {:error, "must be at least 3 characters"}
      end
  end

  tool :explode_tool, description: "Always throws an exception"
  tool :binary_tool, mime_type: "image/png", description: "A binary tool"
  tool :audio_tool, description: "An audio tool"
  tool :with_error_tool, description: "A test tool with an error"
  tool :elicit_tool, description: "A tool that always needs info"
  tool :resume_tool, description: "Calls Session.elicit/3 with state — protocol-agnostic"
  tool :await_tool, description: "Calls Session.elicit/3 with await: true — inline blocking"
  tool :async_elicit_tool, description: "A tool that elicits from a spawned Task"
  tool :url_elicit_tool, description: "A tool that requires URL elicitation"
  tool :elicitation_required_tool, description: "A tool that returns elicitation_required error"

  for i <- 0..200 do
    tool :"zzz_tool_#{String.pad_leading(to_string(i), 3, "0")}",
      description: "do not use",
      function: :zzz_tool
  end

  def zzz_tool(_params, session) do
    {:reply, Tool.text("foo"), session}
  end

  for i <- 0..200 do
    prompt :"zzz_prompt_#{String.pad_leading(to_string(i), 3, "0")}",
      description: "do not use",
      function: :zzz_prompt
  end

  def zzz_prompt(_params, session) do
    {:reply, Prompt.response(user: Prompt.text("foo")), session}
  end

  tool :async_embedded_resource_tool, AsyncModule,
    description: "An asyncronous embedded resource tool"

  tool :embedded_resource_tool, AsyncModule, description: "A embedded resource tool"
  tool :embedded_resource_link_tool, AsyncModule, description: "A embedded resource link tool"

  tool :client_log_tool, description: "A tool that sends a log to the MCP client" do
    field :message, :string, description: "message to log"
  end

  # An inline icon, so it renders without anything serving it.
  @echo_icon "data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAyNCAyNCI+PHBhdGggZD0iTTQgMTJoMTJNMTIgNmw2IDYtNiA2IiBzdHJva2U9IiMyNTYzZWIiIHN0cm9rZS13aWR0aD0iMiIgZmlsbD0ibm9uZSIgc3Ryb2tlLWxpbmVjYXA9InJvdW5kIi8+PC9zdmc+"

  tool :echo_tool,
    description: "A test that echos your message",
    icons: [%{src: @echo_icon, mime_type: "image/svg+xml"}] do
    field :message, :string, required: true, description: "message to echo"
  end

  # `field` cannot express extension keywords such as `x-mcp-header`, so this
  # tool also covers the raw-map `input_schema` form.
  tool :header_echo_tool,
    description: "Echo a header-routed argument",
    input_schema: %{
      type: "object",
      required: [:tenant],
      properties: %{
        tenant: %{type: "string", "x-mcp-header": "Tenant"}
      }
    }

  tool :structured_echo_tool,
    description: "A test that echos your message",
    output_schema: %{
      type: "object",
      required: [:message],
      properties: %{
        message: %{
          type: "string",
          description: "echo"
        }
      }
    } do
    field :message, :string, required: true, description: "message to echo"
  end

  tool :really_long_async_tool, AsyncModule, description: "this will notify of progress"
  tool :timeout_async_tool, AsyncModule, description: "this will timeout!"
  tool :hanging_tool, description: "Never responds, so only cancellation ends it"
  tool :remote_progress_tool, description: "Reports progress from another node, then responds"

  @audio File.read!(@base <> "/game-over.wav")
  def audio_tool(_params, session) do
    {:reply, Tool.audio(@audio, mime_type: "audio/wav"), session}
  end

  tool :async_echo_tool, AsyncModule, description: "A test that echos your message slowly" do
    field :message, :string, required: true, description: "message to echo"
  end

  prompt :explode_prompt, description: "Always throws an exception"
  prompt :binary_prompt, description: "An image prompt"
  prompt :resource_prompt, description: "A resource prompt"

  prompt :async_resource_prompt, AsyncModule,
    description: "A resource prompt that has an async read"

  prompt :input_required_prompt, description: "A prompt that asks the client for context"

  prompt :text_prompt,
    description: "A text prompt",
    completion_function: :text_prompt_complete,
    arguments: [
      %{
        name: "code",
        description: "The code to review",
        required: true
      }
    ]

  resource "myapp:///binary/:id", AsyncModule, :binary_resource,
    completion_function: :binary_resource_complete,
    description: "An image resource",
    mime_type: "image/png"

  @description "Many text resources"
  resource "test:///text/many/:id", :text_resource_many
  resource "test:///text/:id", :text_resource, description: "A text resource"
  resource "explode:///:id", :explode_resource, description: "One that explodes!"

  @description "These are not the resources you are looking for"
  resource "test:///unfound/:id", :resource_unfound

  @test_png File.read!(@base <> "/test.png")
  def binary_tool(_params, session) do
    {:reply, Phantom.Tool.image(@test_png, foo: :bar), session}
  end

  def explode_tool(_params, _session), do: raise("boom")

  def validated_echo_tool(params, session) do
    {:reply, Phantom.Tool.text(params), session}
  end

  def validated_nested_tool(params, session) do
    {:reply, Phantom.Tool.text(params), session}
  end

  def validated_custom_tool(params, session) do
    {:reply, Phantom.Tool.text(params), session}
  end

  def echo_tool(params, session) do
    {:reply, Phantom.Tool.text(params["message"] || ""), session}
  end

  def header_echo_tool(params, session) do
    header = session.assigns[:mcp_param_headers]["mcp-param-tenant"] || "(not sent)"
    {:reply, Tool.text("tenant: #{params["tenant"]}\nMcp-Param-Tenant: #{header}"), session}
  end

  def hanging_tool(_params, session), do: {:noreply, session}

  # Another node stands in for a job that only has the progress reference.
  def remote_progress_tool(_params, session) do
    ref = Session.progress_ref(session)
    target = Enum.find(Node.list(), node(), &String.starts_with?(Atom.to_string(&1), "node"))

    Node.spawn(target, fn ->
      Session.notify_progress(ref, 50, 100, "Halfway on #{node()}")
      Process.sleep(200)
      Session.respond(session, Tool.text("Done"))
    end)

    {:noreply, session}
  end

  def client_log_tool(params, session) do
    message = params["message"] || "client-log-test"
    Phantom.ClientLogger.log(session, :info, %{message: message}, "test")
    {:reply, Tool.text("logged"), session}
  end

  @elicit_name Phantom.Elicit.build(%{
                 message: "What is your info?",
                 requested_schema: [
                   %{
                     type: :string,
                     name: "name",
                     required: true,
                     title: "Your name",
                     description: "for real"
                   },
                   %{
                     type: :string,
                     name: "email",
                     required: true,
                     title: "Your email",
                     description: "for realisies",
                     pattern: Regex.source(~r/^[^@]+@[^@]+\.[^@]+$/),
                     format: :email
                   },
                   %{
                     type: :enum,
                     name: "role",
                     required: true,
                     title: "Your role",
                     description: "Pick one",
                     enum: [
                       {"dev", "Developer"},
                       {"pm", "Product Manager"},
                       {"design", "Designer"}
                     ]
                   }
                 ]
               })
  def resume_tool(
        %{"name" => name},
        %Session{state: %{step: :got_name, origin: origin}} = session
      ) do
    {:reply, Tool.text("resumed name=#{name} origin=#{origin}"), session}
  end

  def resume_tool(params, session) do
    {:noreply,
     Session.elicit(
       session,
       Phantom.Elicit.build(%{
         message: "Your name?",
         requested_schema: [%{name: "name", type: :string, required: true}]
       }),
       state: %{step: :got_name, origin: params["origin"] || "unknown"}
     )}
  end

  def await_tool(_params, session) do
    case Session.elicit(
           session,
           Phantom.Elicit.build(%{
             message: "What color?",
             requested_schema: [%{name: "color", type: :string, required: true}]
           }),
           await: true
         ) do
      {:ok, %{"action" => "accept", "content" => %{"color" => color}}} ->
        {:reply, Tool.text("awaited color=#{color}"), session}

      other ->
        {:reply, Tool.error("await failed: #{inspect(other)}"), session}
    end
  end

  def elicit_tool(_params, session) do
    case Session.elicit(session, @elicit_name) do
      {:ok, %{"action" => "accept", "content" => content}} ->
        {:reply, Tool.text(%{hello: "my name is #{content["name"]}"}), session}

      {:ok, _rejected} ->
        {:reply, Tool.error("Elicitation was rejected"), session}

      :not_supported ->
        {:reply, Tool.text(%{hello: "my name is Joe Schmoe"}), session}

      :timeout ->
        {:reply, Tool.error("Elicitation timed out"), session}

      :error ->
        {:reply, Tool.error("Elicitation failed"), session}
    end
  end

  def async_elicit_tool(_params, session) do
    # Exercises the cross-process elicit path: the Task spawned here
    # runs after the original POST request process has returned
    # `{:noreply, session}`, so `session.elicit`'s captured conn is
    # closed by the time the Task invokes it.
    Task.start(fn ->
      reply =
        case Session.elicit(session, @elicit_name) do
          {:ok, %{"action" => "accept", "content" => content}} ->
            Tool.text(%{hello: "async my name is #{content["name"]}"})

          {:ok, _rejected} ->
            Tool.error("Elicitation was rejected")

          :not_supported ->
            Tool.error("Elicitation not supported")

          :timeout ->
            Tool.error("Elicitation timed out")

          :error ->
            Tool.error("Elicitation failed")
        end

      Session.respond(session, reply)
    end)

    {:noreply, session}
  end

  # Accepting only means the user agreed to open `Test.ElicitationPage`, so
  # the tool then waits for the page to be completed. The mock does not check
  # which user completes the page; a real app must.
  def url_elicit_tool(_params, session) do
    elicitation_id = UUIDv7.generate()
    message = "Please authenticate"
    url = Test.ElicitationPage.start(nil, elicitation_id, message, waiter: self())

    elicitation =
      Phantom.Elicit.url(%{message: message, url: url, elicitation_id: elicitation_id})

    case Session.elicit(session, elicitation, await: true) do
      {:ok, %{"action" => "accept"}} ->
        timeout =
          Application.get_env(:phantom_mcp, :elicitation_page_timeout, to_timeout(minute: 5))

        if Test.ElicitationPage.await(elicitation_id, timeout),
          do: {:reply, Tool.text("Authenticated"), session},
          else: {:reply, Tool.error("Authentication timed out"), session}

      {:ok, _rejected} ->
        {:reply, Tool.error("Authentication was rejected"), session}

      :not_supported ->
        {:reply, Tool.error("URL elicitation not supported"), session}

      :timeout ->
        {:reply, Tool.error("Authentication timed out"), session}

      :error ->
        {:reply, Tool.error("Authentication failed"), session}
    end
  end

  # The URL is the test app's `Test.ElicitationPage`, which completes the
  # elicitation. Accepting only means the user agreed to open it, so the
  # retry checks the page's record and asks again until it is completed.
  # The mock does not check which user completes the page; a real app must.
  def elicitation_required_tool(_params, session) do
    if Test.ElicitationPage.completed?(issued_elicitations(session)) do
      {:reply, Tool.text("Authenticated"), session}
    else
      elicitation_id = UUIDv7.generate()
      message = "Please authenticate first"
      session_id = if not Session.stateless?(session), do: session.id

      {:elicitation_required,
       [
         Phantom.Elicit.url(%{
           message: message,
           url: Test.ElicitationPage.start(session_id, elicitation_id, message),
           elicitation_id: elicitation_id
         })
       ]}
    end
  end

  # Under MCP 2026-07-28 the accepted retry carries the IDs this call issued;
  # under 2025-11-25 it is a new call, so look them up by session.
  defp issued_elicitations(%Session{state: %{elicitation_ids: ids}}), do: ids
  defp issued_elicitations(session), do: Test.ElicitationPage.session_elicitations(session.id)

  def structured_echo_tool(params, session) do
    {:reply, Phantom.Tool.text(%{message: params["message"] || ""}), session}
  end

  def with_error_tool(_params, session) do
    {:reply, Tool.error("an error"), session}
  end

  def explode_prompt(_params, _session), do: raise("boom")

  def binary_prompt(_params, session) do
    {:reply, Phantom.Prompt.response(assistant: Phantom.Prompt.image(@test_png, "image/png")),
     session}
  end

  def resource_prompt(_params, session) do
    case read_resource(session, :text_resource, id: 321) do
      {:ok, uri, resource} ->
        {:reply,
         Phantom.Prompt.response(
           assistant: Phantom.Prompt.embedded_resource(uri, resource),
           user: Phantom.Prompt.text("Wowzers")
         ), session}

      error ->
        error
    end
  end

  def text_prompt_complete("code", _value, session) do
    {:reply,
     %{
       values: ~w[one two],
       has_more: false,
       total: 2
     }, session}
  end

  def input_required_prompt(_params, %Session{request: request} = session) do
    case request.params["inputResponses"] do
      %{"context" => %{"action" => "accept", "content" => %{"context" => context}}} ->
        {:reply, Prompt.response(user: Prompt.text("Context: #{context}")), session}

      # Declined or cancelled: end the prompt rather than ask again.
      %{"context" => %{"action" => _declined}} ->
        {:error, %{code: -32602, message: "The client did not provide context"}, session}

      _ ->
        {:reply,
         Prompt.input_required(
           input_requests: %{
             "context" => %{
               method: "elicitation/create",
               params: %{
                 message: "What context?",
                 requestedSchema: %{
                   type: "object",
                   properties: %{context: %{type: "string"}},
                   required: ["context"]
                 }
               }
             }
           }
         ), session}
    end
  end

  def text_prompt(params, session) do
    {:reply,
     Prompt.response(
       assistant: Prompt.text("You are an Elixir expert"),
       user: Prompt.text("Please review this Elixir code:\n#{params["code"]}")
     ), session}
  end

  def text_resource(params, session) do
    {:reply, Phantom.Resource.text(params), session}
  end

  def explode_resource(_params, _session), do: raise("boom")

  def resource_unfound(_params, session) do
    {:reply, nil, session}
  end

  def text_resource_many(_params, session) do
    data =
      for i <- 1..10 do
        Phantom.Resource.text(to_string(i))
      end

    {:reply, data, session}
  end
end

defmodule AsyncModule do
  @timeout Application.compile_env(:phantom_mcp, :timeout, 0)
  @base "test/support/fixtures"

  require Phantom.Tool, as: Tool
  require Phantom.Prompt, as: Prompt
  require Phantom.Resource, as: Resource
  require Phantom.Session, as: Session, warn: false
  require Phantom.ClientLogger, as: ClientLogger

  @foo_png File.read!(@base <> "/foo.png")
  def binary_resource(%{"id" => "foo"}, session) do
    {:reply, Resource.blob(@foo_png, mime_type: "image/png"), session}
  end

  @bar_png File.read!(@base <> "/bar.png")
  def binary_resource(%{"id" => "bar"}, session) do
    ClientLogger.info("An info log")
    pid = session.pid
    request_id = session.request.id

    Task.async(fn ->
      Process.sleep(@timeout)

      Session.respond(
        pid,
        request_id,
        Resource.response(Resource.blob(@bar_png, mime_type: "image/png"))
      )
    end)

    {:noreply, session}
  end

  def binary_resource_complete("id", _value, session) do
    {:reply, ~w[foo bar], session}
  end

  def async_echo_tool(params, session) do
    request_id = session.request.id
    pid = session.pid

    Task.async(fn ->
      Process.sleep(@timeout)

      Session.respond(
        pid,
        request_id,
        Phantom.Tool.text(params["message"] || "")
      )
    end)

    {:noreply, session}
  end

  def really_long_async_tool(params, session) do
    request_id = session.request.id
    progress_token = Session.progress_token(session)
    pid = session.pid

    Task.async(fn ->
      for i <- 1..4 do
        Process.sleep(@timeout * 5)
        Session.notify_progress(pid, progress_token, i, 4)
      end

      Session.respond(
        pid,
        request_id,
        Phantom.Tool.text(params["message"] || "")
      )
    end)

    {:noreply, session}
  end

  def timeout_async_tool(params, session) do
    ClientLogger.log(session, :warning, %{message: "This will timeout"}, "database")

    Task.async(fn ->
      Process.sleep(@timeout * 15)
      Session.respond(session, Phantom.Tool.text(params["message"] || ""))
    end)

    {:noreply, session}
  end

  def embedded_resource_tool(_params, session) do
    with {:ok, uri, resource} <-
           Test.MCP.Router.read_resource(session, :binary_resource, id: "foo") do
      {:reply, Tool.embedded_resource(uri, resource), session}
    end
  end

  def embedded_resource_link_tool(_params, session) do
    with {:ok, uri, resource_template} <-
           Test.MCP.Router.resource_for(session, :binary_resource, id: "foo") do
      {:reply, Tool.resource_link(uri, resource_template), session}
    end
  end

  def async_embedded_resource_tool(_params, session) do
    with {:ok, uri, resource} <-
           Test.MCP.Router.read_resource(session, :binary_resource, id: "bar") do
      {:reply, Tool.embedded_resource(uri, resource), session}
    end
  end

  def async_resource_prompt(_params, session) do
    case Test.MCP.Router.read_resource(session, :binary_resource, id: "foo") do
      {:ok, uri, resource} ->
        {:reply,
         Phantom.Prompt.response(
           assistant: Phantom.Prompt.embedded_resource(uri, resource),
           user: Phantom.Prompt.text("Wowzers")
         ), session}

      error ->
        error
    end
  end
end
