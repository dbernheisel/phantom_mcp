defmodule Phantom.RedactTest.KeySchema do
  use Phantom.Tool.JSONSchema

  input_schema do
    field :label, :string
    field :value, :string, redact: true
  end
end

defmodule Phantom.RedactTest.Router do
  use Phantom.Router,
    name: "Redact",
    vsn: "1.0",
    events: [buffer_size: 5],
    secret_key_base: String.duplicate("redact-", 10),
    request_state_salt: "redact"

  alias Phantom.Tool

  @description "Connect an account"
  tool :connect_account do
    field :token, :string, required: true, redact: true, validate: :validate_token
    field :region, :string
    field :retries, :integer, redact: true, minimum: 1, maximum: 5, in: [1, 3, 5, 7]

    field :auth, :map do
      field :user, :string
      field :pin, :string, redact: true
    end

    field :keys, {:array, Phantom.RedactTest.KeySchema}

    field :card, :map, redact: true do
      field :number, :integer
    end
  end

  @description "Nothing sensitive"
  tool :plain do
    field :token, :string
  end

  @description "Changes to an account"
  event "account.changed", delivery: [:poll, :push, :webhook] do
    field :token, :string, redact: true
    field :region, :string
  end

  resource "broken:///:id", :broken
  def broken(_params, _session), do: raise("broken resource")

  def authorize_event_subscription(_name, %{"region" => region}, _session)
      when region != "forbidden",
      do: :ok

  def validate_token("invalid" <> _ = token), do: {:error, "#{token} is not valid"}
  def validate_token("tok_" <> _), do: :ok

  def connect_account(%{"region" => "match"} = params, _session) do
    %{"missing" => _} = params
  end

  def connect_account(%{"region" => "case"} = params, _session) do
    case params["token"] do
      :never -> :ok
    end
  end

  def connect_account(%{"region" => "key"} = params, _session), do: Map.fetch!(params, "missing")

  def connect_account(%{"region" => "date"} = params, _session),
    do: Date.from_iso8601!(params["token"])

  def connect_account(%{"region" => "raise"} = params, _session),
    do: raise("can't connect with #{params["token"]}")

  def connect_account(%{"region" => "erlang"} = params, _session),
    do: :erlang.error({:bad_token, params["token"]})

  def connect_account(%{"region" => "throw"} = params, _session), do: throw(params)

  def connect_account(%{"region" => "wait"}, session) do
    send(Phantom.RedactTest, {:waiting, session.pid, session.transport_pid})
    Process.sleep(to_timeout(second: 5))
  end

  def connect_account(%{"region" => "eu"} = params, session) do
    send(session.assigns.test, {:handled, params, session})
    {:reply, Tool.text("connected"), session}
  end

  def plain(%{"token" => "ok"}, session), do: {:reply, Tool.text("ok"), session}

  def account_changed(%{"region" => "exit"} = args, _cursor, _session),
    do: exit({:timeout, {GenServer, :call, [self(), args, 5000]}})

  def account_changed(%{"region" => "shutdown"}, _cursor, _session), do: exit(:shutdown)

  def account_changed(%{"region" => "stop"} = args, _cursor, _session),
    do: exit({:shutdown, args})

  def account_changed(%{"region" => "eu"}, _cursor, _session), do: {:ok, Phantom.Event.batch([])}
end

defmodule Phantom.RedactTest do
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Phantom.Test, only: [build_session: 2, call_tool: 3]
  import Phantom.TestDispatcher, only: [request_tool: 3]

  alias Phantom.Event.Webhook
  alias Phantom.Request
  alias Phantom.RedactTest.Router
  alias Phantom.Tool.JSONSchema

  @mask "**redacted**"
  @secrets ~w[tok_s3cret pin_s3cret key_s3cret 4821482148214821 4242424242424242]

  @args %{
    "token" => "tok_s3cret",
    "region" => "eu",
    "auth" => %{"user" => "ada", "pin" => "pin_s3cret"},
    "keys" => [%{"label" => "main", "value" => "key_s3cret"}],
    "card" => %{"number" => 4_242_424_242_424_242}
  }

  @masked %{
    "token" => @mask,
    "region" => "eu",
    "auth" => %{"user" => "ada", "pin" => @mask},
    "keys" => [%{"label" => "main", "value" => @mask}],
    "card" => @mask
  }

  setup do
    Phantom.Cache.register(Router)
    %{session: build_session(Router, assigns: %{test: self()})}
  end

  # A `:logger` handler that sends each event to the test.
  def log(event, %{config: %{pid: pid}}), do: send(pid, {:log, event})

  # A web server with an app's pipeline around Phantom.
  defp start_server do
    test = self()
    parser = Plug.Parsers.init(parsers: [{:json, json_decoder: JSON}], pass: ["*/*"])
    phantom = Phantom.Plug.init(router: Router, validate_origin: false)

    plug = fn conn, _opts ->
      conn = conn |> Plug.Conn.fetch_query_params() |> Plug.Parsers.call(parser)
      send(test, {:plug_conn, :before, conn})
      conn = Phantom.Plug.call(conn, phantom)
      send(test, {:plug_conn, :after, conn})
      conn
    end

    server =
      start_supervised!({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/mcp"
  end

  defp post_tool(url, args) do
    Req.post(url,
      retry: false,
      headers: [{"accept", "application/json, text/event-stream"}],
      json: %{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "connect_account", arguments: args}
      }
    )
  end

  defp refute_secrets(text) do
    for secret <- @secrets, do: refute(text =~ secret)
  end

  defp request(method, name, arguments) do
    {:ok, request} =
      Request.build(
        %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => method,
          "params" => %{"name" => name, "arguments" => arguments}
        },
        Router
      )

    request
  end

  defp attach(event) do
    ref = :telemetry_test.attach_event_handlers(self(), [event])
    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  describe "field option" do
    test "defaults to false and accepts a boolean" do
      assert %{redact: false} = JSONSchema.build_field(:token, :string)
      assert %{redact: true} = JSONSchema.build_field(:token, :string, redact: true)
    end

    test "raises at compile time when it isn't a boolean" do
      for value <- [nil, "true", :yes] do
        assert_raise ArgumentError, ~r/:redact.*:token.*must be a boolean/, fn ->
          defmodule Invalid do
            use Phantom.Router, name: "Invalid", vsn: "1.0"

            tool :invalid do
              field :token, :string, redact: value
            end

            def invalid(_params, session), do: {:noreply, session}
          end
        end
      end
    end

    test "leaves the schema sent to clients as it is" do
      build = fn redact ->
        JSONSchema.build_from_fields([
          JSONSchema.build_field(:token, :string, required: true, redact: redact),
          JSONSchema.build_field(:auth, :map,
            children: [JSONSchema.build_field(:pin, :string, redact: redact)]
          )
        ])
      end

      assert JSONSchema.to_json(build.(true)) == JSONSchema.to_json(build.(false))
    end

    test "tools/list doesn't mention it", %{session: session} do
      {:reply, %{tools: tools}, _session} =
        Router.dispatch_method("tools/list", %{}, nil, session)

      json = JSON.encode!(tools)
      assert json =~ "token"
      refute json =~ "redact"
    end
  end

  describe "the handler" do
    test "receives the real values", %{session: session} do
      assert %{content: [%{text: "connected"}]} = call_tool(session, :connect_account, @args)
      assert_receive {:handled, @args, _session}
    end
  end

  describe "inspect/1" do
    test "masks a request" do
      request = request("tools/call", "connect_account", @args)

      assert request.params["arguments"] == @args
      assert inspect(request, limit: :infinity) =~ inspect(@masked)
      refute_secrets(inspect(request, limit: :infinity, structs: true))
    end

    test "masks the session a handler gets", %{session: session} do
      call_tool(session, :connect_account, @args)
      assert_receive {:handled, _params, session}
      refute_secrets(inspect(session, limit: :infinity, printable_limit: :infinity))
    end

    test "shows a request to a tool without redacted fields" do
      assert inspect(request("tools/call", "plain", %{"token" => "shown"})) =~ "shown"
    end

    test "masks every argument when the tool isn't known" do
      inspected = inspect(request("tools/call", "conect_account", @args))
      assert inspected =~ ~s("arguments" => "#{@mask}")
      refute_secrets(inspected)
    end

    test "masks an elicitation's answer to a redacted field" do
      for {name, content} <- [
            {"connect_account", %{"token" => @mask, "region" => "eu"}},
            {"conect_account", @mask}
          ] do
        params = %{
          "name" => name,
          "inputResponses" => %{
            "elicitation" => %{
              "action" => "accept",
              "content" => %{"token" => "tok_s3cret", "region" => "eu"}
            },
            "declined" => %{"action" => "decline"}
          }
        }

        assert %{"inputResponses" => %{"elicitation" => answer, "declined" => _}} =
                 Request.redact_params("tools/call", params, Router)

        assert answer == %{"action" => "accept", "content" => content}
        refute_secrets(inspect(%Request{method: "tools/call", params: params, router: Router}))
      end
    end

    test "masks an elicitation's answer that names no tool" do
      answer = %{"action" => "accept", "content" => %{"token" => "tok_s3cret"}}
      masked = %{"action" => "accept", "content" => @mask}

      update = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tasks/update",
        "params" => %{"taskId" => "task-1", "inputResponses" => %{"elicitation" => answer}}
      }

      response = %{"jsonrpc" => "2.0", "id" => "elicit-1", "result" => answer}

      assert %{
               "params" => %{
                 "taskId" => "task-1",
                 "inputResponses" => %{"elicitation" => ^masked}
               }
             } =
               Request.redact_body(update, Router)

      assert %{"id" => "elicit-1", "result" => ^masked} = Request.redact_body(response, Router)

      for body <- [update, response] do
        {:ok, request} = Request.build(body, Router)
        assert inspect(request) =~ @mask
        refute_secrets(inspect(request))
      end

      # Other results a client sends stay as they are.
      roots = %{"jsonrpc" => "2.0", "id" => 2, "result" => %{"roots" => []}}
      assert Request.redact_body(roots, Router) == roots
    end

    test "masks values of the wrong shape" do
      for args <- [
            "tok_s3cret",
            ["tok_s3cret"],
            %{"auth" => "pin_s3cret"},
            %{"keys" => "key_s3cret"}
          ] do
        refute_secrets(inspect(request("tools/call", "connect_account", args)))
      end
    end

    test "masks params that aren't an object" do
      assert Request.redact_params("tools/call", nil, Router) == nil
      assert Request.redact_params("tools/call", ["tok_s3cret"], Router) == @mask
      assert inspect(%Request{method: "tools/call"}) =~ "params: nil"
    end

    test "masks an event subscription" do
      args = %{"token" => "tok_s3cret", "region" => "eu"}
      refute_secrets(inspect(request("events/subscribe", "account.changed", args)))

      inspected = inspect(%Webhook{router: Router, name: "account.changed", arguments: args})
      assert inspected =~ ~s("region" => "eu")
      refute_secrets(inspected)
    end
  end

  describe "validation errors" do
    test "don't show a redacted value", %{session: session} do
      args = %{
        "token" => 4_821_482_148_214_821,
        "retries" => 4_242_424_242_424_242,
        "auth" => %{"user" => 12, "pin" => 4_821_482_148_214_821},
        "card" => %{"number" => "4242424242424242"}
      }

      assert {:jsonrpc_error, %{data: %{validation_errors: errors}}} =
               call_tool(session, :connect_account, args)

      assert "Field token: expected string, got #{@mask}" in errors
      assert "Field auth.user: expected string, got 12" in errors
      assert "Field auth.pin: expected string, got #{@mask}" in errors
      assert "Field card.number: expected integer, got #{@mask}" in errors
      assert "Field retries: value #{@mask} is greater than maximum 5" in errors
      refute_secrets(Enum.join(errors, "\n"))
    end

    test "don't show the reason a redacted field's validator returns" do
      validate = fn value -> {:error, "#{inspect(value)} is not valid"} end

      schema =
        JSONSchema.build_from_fields([
          JSONSchema.build_field(:region, :string, validate: validate),
          JSONSchema.build_field(:token, :string, redact: true, validate: validate),
          JSONSchema.build_field(:card, :map,
            redact: true,
            children: [JSONSchema.build_field(:number, :string, validate: validate)]
          ),
          JSONSchema.build_field(:auth, :map,
            validate: validate,
            children: [JSONSchema.build_field(:pin, :string, redact: true)]
          ),
          JSONSchema.build_field(:key, :string,
            redact: true,
            validate: validate,
            message: "must start with key_"
          )
        ])

      assert {:error, errors} =
               JSONSchema.maybe_validate(schema, %{
                 "region" => "eu",
                 "token" => "tok_s3cret",
                 "card" => %{"number" => "4242424242424242"},
                 "auth" => %{"pin" => "pin_s3cret"},
                 "key" => "key_s3cret"
               })

      assert Enum.sort(errors) == [
               "Field auth: is invalid",
               "Field card.number: is invalid",
               "Field key: must start with key_",
               "Field region: \"eu\" is not valid",
               "Field token: is invalid"
             ]
    end

    test "arguments that aren't an object are refused without showing them", %{session: session} do
      ref = attach([:phantom, :dispatch, :exception])

      for args <- [["tok_s3cret"], "tok_s3cret", nil] do
        params = %{"name" => "connect_account", "arguments" => args}

        {:ok, request} =
          Request.build(
            %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => params},
            Router
          )

        assert {:error, %{data: %{validation_errors: ["$: expected object"]}}, _session} =
                 Router.dispatch_method(["tools/call", params, request, session])
      end

      refute_received {[:phantom, :dispatch, :exception], ^ref, _, %{request: %{router: Router}}}
    end

    test "a validator that raises doesn't show the value" do
      fields =
        JSONSchema.build_from_fields([
          JSONSchema.build_field(:token, :string,
            redact: true,
            validate: {Router, :validate_token, []}
          )
        ])

      {exception, stacktrace} =
        try do
          JSONSchema.maybe_validate(fields, %{"token" => "key_s3cret"})
        rescue
          exception -> {exception, __STACKTRACE__}
        end

      assert %FunctionClauseError{} = exception
      refute_secrets(Exception.format(:error, exception, stacktrace))
    end
  end

  describe "telemetry" do
    test "dispatch metadata is masked", %{session: session} do
      ref = attach([:phantom, :dispatch, :start])
      call_tool(session, :connect_account, @args)

      assert_receive {[:phantom, :dispatch, :start], ^ref, _,
                      %{params: %{"name" => "connect_account"} = params, request: request}}

      assert params["arguments"] == @masked
      assert request.params["arguments"] == @args
      refute_secrets(inspect(request, limit: :infinity))
    end

    test "dispatch metadata is unchanged without redacted fields", %{session: session} do
      ref = attach([:phantom, :dispatch, :start])
      call_tool(session, :plain, %{"token" => "ok"})

      assert_receive {[:phantom, :dispatch, :start], ^ref, _, %{params: %{"name" => "plain"} = p}}
      assert p["arguments"] == %{"token" => "ok"}
    end

    for region <- ~w[match case key date raise erlang none] do
      test "a handler's #{region} exception is masked", %{session: session} do
        ref = attach([:phantom, :dispatch, :exception])
        args = %{@args | "region" => unquote(region)}

        assert {:jsonrpc_error, error} = call_tool(session, :connect_account, args)
        refute_secrets(inspect(error))

        assert_receive {[:phantom, :dispatch, :exception], ^ref, _,
                        %{method: "tools/call", request: %{router: Router}} = meta}

        refute_secrets(Exception.format(:error, meta.reason, meta.stacktrace))
        refute_secrets(inspect(meta, limit: :infinity, printable_limit: :infinity))
        assert Exception.format_stacktrace(meta.stacktrace) =~ "Phantom.Router.run_handler/5"
      end
    end

    test "masks an elicitation's answer of the wrong shape in every event" do
      start = attach([:phantom, :dispatch, :start])
      exception = attach([:phantom, :dispatch, :exception])

      session =
        build_session(Router, protocol_version: "2026-07-28", assigns: %{test: self()})

      params = %{
        "name" => "connect_account",
        "arguments" => %{@args | "region" => "raise"},
        "inputResponses" => %{
          "elicitation" => %{"action" => "accept", "content" => "pin_s3cret"}
        }
      }

      request = %{
        session.request
        | id: 1,
          method: "tools/call",
          params: params,
          router: Router
      }

      binding = Phantom.RequestState.binding(request, session)
      secret = String.duplicate("redact-", 10)
      token = Phantom.RequestState.encode(:asked, binding, secret, "redact")
      params = Map.put(params, "requestState", token)
      request = %{request | params: params}

      Router.dispatch_method(["tools/call", params, request, %{session | pid: self()}])

      assert_receive {[:phantom, :dispatch, :start], ^start, _, started}
      assert_receive {[:phantom, :dispatch, :exception], ^exception, _, raised}
      assert %{"action" => "accept", "content" => @mask, "token" => @mask} = raised.params
      refute_secrets(inspect(started, limit: :infinity))
      refute_secrets(inspect(raised, limit: :infinity))
    end

    test "a masked exception keeps its type and HTTP status" do
      schema =
        JSONSchema.build_from_fields([JSONSchema.build_field(:token, :string, redact: true)])

      assert %Plug.BadRequestError{message: @mask, plug_status: 400} =
               catch_error(
                 JSONSchema.reraise(
                   :error,
                   Plug.BadRequestError.exception(message: "tok_s3cret"),
                   [],
                   schema
                 )
               )
    end

    test "a handler's exception keeps its arguments without redacted fields", ctx do
      ref = attach([:phantom, :dispatch, :exception])
      call_tool(ctx.session, :plain, %{"token" => "shown"})

      assert_receive {[:phantom, :dispatch, :exception], ^ref, _,
                      %{request: %{params: %{"name" => "plain"}}} = meta}

      assert Exception.format_stacktrace(meta.stacktrace) =~ "shown"
    end
  end

  describe "logs and crash reports" do
    require Logger

    test "logging a request or a session is masked", %{session: session} do
      call_tool(session, :connect_account, @args)
      assert_receive {:handled, _params, session}

      log =
        capture_log(fn ->
          Logger.error("request: #{inspect(session.request, limit: :infinity)}")
          Logger.error(inspect(session, limit: :infinity))
        end)

      assert log =~ @mask
      refute_secrets(log)
    end

    # The VM logs the crash after the worker has exited, so `capture_log/1` can
    # end too early to see it.
    @tag :capture_log
    test "a value the handler throws is masked", %{session: session} = ctx do
      :ok = :logger.add_handler(ctx.test, __MODULE__, %{config: %{pid: self()}})
      on_exit(fn -> :logger.remove_handler(ctx.test) end)

      args = %{@args | "region" => "throw"}
      params = %{"name" => "connect_account", "arguments" => args}
      request = request("tools/call", "connect_account", args)
      Router.dispatch_method("tools/call", params, request, %{session | pid: self()})
      assert_receive {:phantom_worker_started, 1, worker}

      assert_receive {:log, %{meta: %{pid: ^worker}} = event}, to_timeout(second: 5)
      logged = inspect(event, limit: :infinity, printable_limit: :infinity)
      assert logged =~ "nocatch"
      assert logged =~ @mask
      refute_secrets(logged)
    end

    test "the reason an event handler exits with is masked", %{session: session} do
      {:ok, event} = Phantom.Event.fetch_type(Router, "account.changed")

      fetch =
        &Phantom.Event.fetch(event, %{"token" => "tok_s3cret", "region" => &1}, nil, session, [])

      assert catch_exit(fetch.("exit")) == {:timeout, @mask}
      assert catch_exit(fetch.("shutdown")) == :shutdown
      assert catch_exit(fetch.("stop")) == {:shutdown, @mask}
    end

    test "the crash of an HTTP request's process is masked" do
      Process.flag(:trap_exit, true)

      log =
        capture_log(fn ->
          args = %{@args | "token" => "key_s3cret"}
          pid = request_tool("connect_account", args, router: Router)
          assert_receive {:EXIT, ^pid, _reason}, to_timeout(second: 5)
        end)

      assert log =~ "FunctionClauseError"
      assert log =~ "State:"
      assert log =~ @mask
      refute_secrets(log)
    end

    test "the client's credentials are masked in the crash of an HTTP request's process" do
      Process.flag(:trap_exit, true)
      url = start_server()

      log =
        capture_log(fn ->
          Req.post(url <> "?api_key=tok_s3cret",
            retry: false,
            headers: [
              {"accept", "application/json, text/event-stream"},
              {"authorization", "Bearer tok_s3cret"},
              {"cookie", "session=pin_s3cret"},
              {"x-api-key", "key_s3cret"}
            ],
            json: %{
              jsonrpc: "2.0",
              id: 1,
              method: "resources/read",
              params: %{uri: "broken:///1"}
            }
          )
        end)

      assert log =~ "broken resource"
      assert log =~ "State:"
      refute_secrets(log)
    end

    for kind <- [:cast, :call] do
      @kind kind
      test "a session's process that crashes on an unknown #{kind} is masked" do
        Process.register(self(), __MODULE__)
        url = start_server()

        log =
          capture_log(fn ->
            spawn(fn -> post_tool(url, %{@args | "region" => "wait"}) end)
            assert_receive {:waiting, pid, transport}, to_timeout(second: 5)
            monitor = Process.monitor(transport)

            if @kind == :cast,
              do: GenServer.cast(pid, :unknown),
              else: catch_exit(GenServer.call(pid, :unknown))

            assert_receive {:DOWN, ^monitor, :process, ^transport, _reason},
                           to_timeout(second: 5)
          end)

        # The process's own report, and Bandit's.
        crash = "no function clause matching in Phantom.Session.handle_#{@kind}/"
        assert [_, _, _ | _] = String.split(log, crash)
        assert log =~ "State:"
        refute_secrets(log)
      end
    end

    test "the app's plugs get the request's body back" do
      post_tool(start_server(), %{@args | "region" => "date"})
      assert_receive {:plug_conn, :before, before}
      assert_receive {:plug_conn, :after, conn}
      assert %{"params" => %{"arguments" => %{"token" => "tok_s3cret"}}} = conn.body_params
      assert {conn.body_params, conn.params} == {before.body_params, before.params}
    end

    test "the status of a session's process is masked", %{session: session} do
      raw = %{
        "method" => "tools/call",
        "params" => %{"name" => "connect_account", "arguments" => @args}
      }

      status =
        Phantom.Session.format_status(%{
          state: %{session: session},
          message: {:phantom_dispatch, [raw]}
        })

      refute_secrets(inspect(status, limit: :infinity))
      assert inspect(status, limit: :infinity) =~ inspect(@masked)
    end

    test "an elicitation's answer in a session's message is masked", %{session: session} do
      answer = %{"action" => "accept", "content" => %{"token" => "tok_s3cret"}}
      state = %{session: session}

      for tag <- [:phantom_client_response, :phantom_elicitation_response] do
        assert %{message: {^tag, "elicit-1", %{"action" => "accept", "content" => @mask}}} =
                 Phantom.Session.format_status(%{
                   state: state,
                   message: {tag, "elicit-1", answer}
                 })
      end
    end

    test "an error from stdio is masked", %{session: session} do
      {:ok, output} = StringIO.open("")
      state = stdio_state(session, output)

      raw = %{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "connect_account", "arguments" => %{"token" => "key_s3cret"}}
      }

      warning =
        capture_io(:stderr, fn ->
          Phantom.Session.handle_info({:phantom_dispatch, [raw]}, state)
        end)

      assert warning =~ "Phantom.Stdio dispatch error"
      refute_secrets(warning)
      refute_secrets(StringIO.flush(output))
    end

    test "a failing event handler is masked in events/poll" do
      session = build_session(Router, protocol_version: "2026-07-28")
      args = %{"token" => "tok_s3cret", "region" => "none"}
      params = %{"name" => "account.changed", "arguments" => args}

      {exception, stacktrace} =
        try do
          Router.dispatch_method("events/poll", params, session.request, session)
        rescue
          exception -> {exception, __STACKTRACE__}
        end

      formatted = Exception.format(:error, exception, stacktrace)
      assert formatted =~ "account_changed/3"
      refute_secrets(formatted)
    end

    test "a failing event authorization is masked", %{session: session} do
      {:ok, event} = Phantom.Event.fetch_type(Router, "account.changed")
      args = %{"token" => "tok_s3cret", "region" => "forbidden"}

      log =
        capture_log(fn ->
          assert {:forbidden, _error} =
                   Phantom.Router.authorize_event_subscription(Router, event, args, session)
        end)

      assert log =~ "failed closed"
      refute_secrets(log)
    end

    test "a failing event handler and its stream are masked", %{session: session} do
      {:ok, event} = Phantom.Event.fetch_type(Router, "account.changed")
      args = %{"token" => "tok_s3cret", "region" => "none"}

      state = %{
        event: event,
        args: args,
        cursor: nil,
        session: %{session | pid: self()},
        heartbeat: nil,
        heartbeat_ms: to_timeout(minute: 1),
        poll: nil,
        request_id: 1
      }

      log =
        capture_log(fn ->
          Phantom.Event.Stream.handle_info({:phantom_event, Router, event.name}, state)
        end)

      assert log =~ "FunctionClauseError"
      refute_secrets(log)
      refute_secrets(inspect(Phantom.Event.Stream.format_status(%{state: state})))
    end
  end

  defp stdio_state(session, output) do
    %{
      session: %{session | pid: self(), close_after_complete: false},
      timeout: :infinity,
      timer: nil,
      log_level: 5,
      stream_fun: fn state, _id, _event, payload ->
        IO.write(output, JSON.encode!(payload))
        state
      end
    }
  end
end
