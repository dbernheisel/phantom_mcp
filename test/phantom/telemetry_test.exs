defmodule Phantom.TelemetryTest.Router do
  use Phantom.Router,
    name: "Finished",
    vsn: "1.0",
    secret_key_base: "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption",
    request_state_salt: "phantom test salt"

  alias Phantom.Elicit
  alias Phantom.Prompt
  alias Phantom.Resource
  alias Phantom.Session
  alias Phantom.Tasks
  alias Phantom.Tool

  import Plug.Conn, only: [get_req_header: 2]

  @created_at ~U[2026-12-23 10:30:00Z]

  @form Elicit.form(%{
          message: "Which color?",
          requested_schema: [
            %{name: "color", type: :string, required: true, default: "default_s3cret"},
            %{name: "count", type: :integer, required: false}
          ]
        })

  @url Elicit.url(%{
         message: "Sign in",
         url: "https://login.example.com/oauth?token=url_s3cret",
         elicitation_id: "flow-1"
       })

  tool :ok, description: "Works"
  tool :slow_error, description: "Fails slowly"
  tool :boom, description: "Raises"
  tool :text_error, description: "Answers with an error that isn't a map"
  tool :async, description: "Answers from a task"
  tool :start_task, description: "Answers with a task"
  tool :ask, description: "Waits for a form"
  tool :ask_briefly, description: "Waits for a form, but not for long"
  tool :ask_badly, description: "Waits for a form, and raises with the answer"
  tool :throws, description: "Throws"
  tool :throws_late, description: "Throws"
  tool :hang, description: "Never answers"
  tool :binary_text, description: "Answers with text that JSON can't hold"
  tool :ask_url, description: "Waits for a URL"
  tool :reenter, description: "Asks, and runs again with the answer"
  tool :url_required, description: "Needs a URL visited first"

  @description "Has a secret"
  tool :secret do
    field :token, :string, redact: true
    field :region, :string
  end

  @description "Answers with a secret in a term that JSON can't hold"
  tool :secret_term do
    field :token, :string, redact: true
  end

  @description "A greeting"
  prompt :greet, arguments: []

  @description "An order"
  resource "myapp://orders/:id", :order, mime_type: "text/plain"

  @description "An order that can't be read"
  resource "myapp://broken/:id", :broken, mime_type: "text/plain"

  @description "An order answered from a task"
  resource "myapp://async/:id", :async_order, mime_type: "text/plain"

  @description "Text that JSON can't hold"
  resource "myapp://binary", :binary, mime_type: "text/plain"

  @description "The settings"
  resource "myapp://settings", :settings, mime_type: "text/plain"

  def connect(session, %Plug.Conn{} = conn) do
    case get_req_header(conn, "x-principal") do
      [principal] -> {:ok, Session.put_principal(session, principal)}
      [] -> {:ok, session}
    end
  end

  def connect(session, _stdio), do: {:ok, session}

  def ok(_params, session), do: {:reply, Tool.text("héllo"), session}

  def slow_error(_params, session) do
    Process.sleep(200)
    {:reply, Tool.error("failed"), session}
  end

  def boom(_params, _session), do: raise("boom")
  def text_error(_params, session), do: {:error, "just text", session}

  def async(_params, session) do
    Task.start(fn ->
      Process.sleep(50)
      Session.respond(session, Tool.text("later"))
    end)

    {:noreply, session}
  end

  def start_task(_params, session), do: {:reply, task("task-1"), session}

  def ask(_params, session), do: answer(Session.elicit(session, @form, await: true), session)

  def ask_briefly(_params, session),
    do: answer(Session.elicit(session, @form, await: true, timeout: 20), session)

  def ask_badly(_params, session) do
    {:ok, answer} = Session.elicit(session, @form, await: true)
    raise "can't use #{inspect(answer)}"
  end

  def throws(_params, _session), do: throw(:ball)

  def throws_late(_params, session) do
    send(:telemetry_test_late, {:thrower, self(), session.pid})

    receive do
      :throw -> throw(:ball)
    end
  end

  def hang(_params, session), do: {:noreply, session}

  def secret_term(%{"token" => token}, session),
    do: {:reply, %{content: [], structuredContent: %{token: {:tuple, token}}}, session}

  def binary_text(_params, session), do: {:reply, Tool.text(<<255>>), session}
  def binary(_params, session), do: {:reply, text(<<255>>), session}

  def ask_url(_params, session), do: answer(Session.elicit(session, @url, await: true), session)

  def reenter(_params, %Session{state: :asked} = session),
    do: {:reply, Tool.text("done"), session}

  def reenter(_params, session), do: {:noreply, Session.elicit(session, @form, state: :asked)}

  def url_required(_params, _session), do: {:elicitation_required, [@url]}

  def secret(_params, session), do: {:reply, Tool.text("ok"), session}

  def greet(_params, session),
    do: {:reply, Prompt.response([user: Prompt.text("hi")], session.request.spec), session}

  def order(%{"id" => id}, session), do: {:reply, text(id), session}

  def broken(%{"id" => id} = params, _session) do
    if id == "missing", do: Map.fetch!(params, "nope"), else: raise("can't read #{id}")
  end

  def async_order(%{"id" => id}, session) do
    response = Resource.response(text(id))
    Task.start(fn -> Session.respond(session, response) end)
    {:noreply, session}
  end

  def settings(_params, session), do: {:reply, text("dark"), session}

  def get_task(id, _session), do: {:ok, task(id)}
  def cancel_task(_task, _session), do: :ok

  defp task(id), do: Tasks.new(id: id, status: :working, created_at: @created_at)

  defp text(text), do: Resource.text(text, uri: "myapp://x", mime_type: "text/plain")

  defp answer(answer, session), do: {:reply, Tool.text(inspect(answer)), session}
end

defmodule Phantom.TelemetryTest.PlainRouter do
  use Phantom.Router, name: "Plain", vsn: "1.0"
end

defmodule Phantom.TelemetryTest.ClosedAdapter do
  # The client is gone, so nothing can be written to it.
  defdelegate send_chunked(payload, status, headers), to: Plug.Adapters.Test.Conn
  def chunk(_payload, _body), do: {:error, :closed}
end

defmodule Phantom.TelemetryTest.ResetAdapter do
  # Bandit raises when the client is gone before the response has started.
  def send_chunked(_payload, _status, _headers),
    do: raise(Bandit.TransportError, message: "closed", error: :closed)
end

defmodule Phantom.TelemetryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Phantom.TestDispatcher, only: [call: 2]
  import Plug.Conn
  import Plug.Test, only: [conn: 2, conn: 3]

  alias Phantom.TelemetryTest.PlainRouter
  alias Phantom.TelemetryTest.Router
  alias Phantom.MockIO

  @start [:phantom, :dispatch, :start]
  @stop [:phantom, :dispatch, :stop]
  @exception [:phantom, :dispatch, :exception]
  @task_sent [:phantom, :task, :sent]
  @requested [:phantom, :elicitation, :requested]
  @resolved [:phantom, :elicitation, :resolved]

  @trace_id "0af7651916cd43dd8448eb211c80319c"
  @parent_id "b7ad6b7169203331"
  @traceparent "00-#{@trace_id}-#{@parent_id}-01"
  @wait to_timeout(second: 5)

  @client %{"name" => "Ada's client", "version" => "2.1"}

  setup ctx do
    Phantom.Cache.register(Router)
    Phantom.Cache.register(PlainRouter)

    ref =
      :telemetry_test.attach_event_handlers(self(), [
        @start,
        @stop,
        @exception,
        @task_sent,
        @requested,
        @resolved
      ])

    on_exit(fn -> :telemetry.detach(ref) end)
    # Handlers are global, so each test finds its own events by its request IDs.
    %{ref: ref, id: "#{ctx.test}"}
  end

  defp modern_meta(meta) do
    Map.merge(
      %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{
          "elicitation" => %{"url" => %{}},
          "extensions" => %{"io.modelcontextprotocol/tasks" => %{}}
        }
      },
      meta
    )
  end

  defp post(id, method, params, opts \\ []) do
    :post
    |> conn("/mcp", %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    |> put_req_header("content-type", "application/json")
    |> call(Map.merge(%{router: Router}, Map.new(opts)))
  end

  defp modern(id, method, params, opts \\ []) do
    {meta, opts} = Keyword.pop(opts, :meta, %{})
    {principal, opts} = Keyword.pop(opts, :principal)
    name = params["name"] || params["uri"] || params["taskId"] || ""

    headers = fn conn ->
      conn = if principal, do: put_req_header(conn, "x-principal", principal), else: conn

      conn
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", method)
      |> put_req_header("mcp-name", name)
    end

    post(id, method, Map.put(params, "_meta", modern_meta(meta)), [before_call: headers] ++ opts)
  end

  defp answer_elicitation(session_id, elicitation_id, reply) do
    :post
    |> conn("/mcp", Map.merge(%{"jsonrpc" => "2.0", "id" => elicitation_id}, reply))
    |> put_req_header("content-type", "application/json")
    |> call(%{router: Router, session_id: session_id, listener: nil})
  end

  # A session whose client can answer elicitations.
  defp initialize(id, client \\ @client) do
    session_id = "session #{id}"
    id = "initialize #{id}"

    params = %{
      "protocolVersion" => "2025-11-25",
      "capabilities" => %{"elicitation" => %{"url" => %{}}}
    }

    params = if client, do: Map.put(params, "clientInfo", client), else: params
    post(id, "initialize", params, session_id: session_id)
    assert_receive {:response, ^id, "message", %{result: _}}, @wait
    session_id
  end

  # Each request that starts ends in one of these.
  defp ended(ref, id) do
    assert_receive {[:phantom, :dispatch, last], ^ref, %{duration: duration},
                    %{request_id: ^id} = meta}
                   when last in [:stop, :exception],
                   @wait

    assert last == if(meta.outcome == :exception, do: :exception, else: :stop)
    assert_received {@start, ^ref, _, %{request: %{id: ^id}} = started}
    assert started.telemetry_span_context == meta.telemetry_span_context
    Map.put(meta, :duration, duration)
  end

  defp refute_ended(ref, id) do
    refute_receive {@stop, ^ref, _, %{request_id: ^id}}
    refute_received {@exception, ^ref, _, %{request_id: ^id}}
  end

  defp tool(name, args \\ %{}), do: %{"name" => name, "arguments" => args}

  defp all(term), do: inspect(term, limit: :infinity, printable_limit: :infinity, structs: false)

  # The JSON of each message in an SSE response's body.
  defp sse_data(body) do
    for event <- String.split(body, "\n\n", trim: true),
        ["event: message", "data: " <> json] <- [String.split(event, "\n")],
        do: json
  end

  describe "dispatch" do
    test "a tool error keeps the time its handler took", %{ref: ref, id: id} do
      post(id, "tools/call", tool("slow_error"))

      assert %{outcome: :tool_error, error_code: nil, method: "tools/call", name: "slow_error"} =
               event = ended(ref, id)

      assert System.convert_time_unit(event.duration, :native, :millisecond) >= 200
      refute_ended(ref, id)
    end

    test "a successful tool", %{ref: ref, id: id} do
      post(id, "tools/call", tool("ok"), session_id: "session #{id}")

      assert %{outcome: :ok, error_code: nil, task: nil, params: params} =
               event = ended(ref, id)

      assert event.session_id == "session #{id}"
      assert params == tool("ok")
      refute Map.has_key?(event, :kind)
    end

    test "a JSON-RPC error", %{ref: ref, id: id} do
      post(id, "tools/call", tool("unknown"))

      assert %{outcome: :jsonrpc_error, error_code: -32602, name: "unknown"} = ended(ref, id)
    end

    test "a JSON-RPC error that isn't an object still answers", %{ref: ref, id: id} do
      post(id, "tools/call", tool("text_error"))
      assert %{outcome: :jsonrpc_error, error_code: nil} = ended(ref, id)
      assert_receive {:response, ^id, "message", %{error: "just text"}}, @wait
    end

    test "a method the router doesn't have", %{ref: ref, id: id} do
      post(id, "nope", %{})
      assert %{outcome: :jsonrpc_error, error_code: -32601, name: nil} = ended(ref, id)
    end

    test "a handler that raises", %{ref: ref, id: id} do
      post(id, "tools/call", tool("boom"))

      assert %{outcome: :exception, error_code: -32603, kind: :error} = event = ended(ref, id)
      assert %RuntimeError{message: "boom"} = event.reason
      assert [{Router, :boom, 2, _} | _] = event.stacktrace
      refute_ended(ref, id)
    end

    test "a prompt and a resource", %{ref: ref, id: id} do
      post(id, "prompts/get", tool("greet"))
      assert %{outcome: :ok, name: "greet", duration: duration} = ended(ref, id)
      assert duration > 0

      id = "resource #{id}"
      post(id, "resources/read", %{"uri" => "myapp://settings"})
      assert %{outcome: :ok, method: "resources/read", duration: duration} = ended(ref, id)
      assert duration > 0
    end

    test "an async tool once, when it answers", %{ref: ref, id: id} do
      post(id, "tools/call", tool("async"))
      event = ended(ref, id)
      assert event.outcome == :ok
      assert System.convert_time_unit(event.duration, :native, :millisecond) >= 50
      refute_ended(ref, id)
    end

    test "a tool that needs a URL visited first asks for input", %{ref: ref, id: id} do
      post(id, "tools/call", tool("url_required"))
      assert %{outcome: :input_required, error_code: -32042} = ended(ref, id)

      id = "modern #{id}"
      modern(id, "tools/call", tool("url_required"))
      assert %{outcome: :input_required, error_code: nil} = ended(ref, id)
    end

    test "a notification, which has no response", %{ref: ref, id: id} do
      params = %{"requestId" => id}

      :post
      |> conn("/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/x", "params" => params})
      |> put_req_header("content-type", "application/json")
      |> call(%{router: Router})

      assert_receive {@start, ^ref, _, %{params: %{"requestId" => ^id}} = started}, @wait
      assert_receive {@stop, ^ref, _, %{params: %{"requestId" => ^id}} = meta}, @wait
      assert %{outcome: :ok, request_id: nil, response_size: nil} = meta
      assert started.telemetry_span_context == meta.telemetry_span_context
    end

    test "a call that's cancelled", %{ref: ref, id: id} do
      session_id = "session #{id}"
      post(id, "tools/call", tool("hang"), session_id: session_id)
      assert_receive {@start, ^ref, _, %{request: %{id: ^id}} = started}, @wait
      refute_ended(ref, id)
      send(self(), {@start, ref, %{}, started})

      :post
      |> conn("/mcp", %{
        "jsonrpc" => "2.0",
        "method" => "notifications/cancelled",
        "params" => %{"requestId" => id}
      })
      |> put_req_header("content-type", "application/json")
      |> call(%{router: Router, session_id: session_id})

      assert %{outcome: :cancelled, name: "hang", response_size: nil} = ended(ref, id)
      refute_ended(ref, id)
    end

    test "a call whose stream closes first", %{ref: ref, id: id} do
      stream = post(id, "tools/call", tool("hang"))
      assert_receive {:plug_conn, :sent}, @wait
      Phantom.Session.finish(stream)
      assert %{outcome: :cancelled} = ended(ref, id)
    end

    test "a call whose response can't be written", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      closed = fn conn ->
        put_in(conn.adapter, {Phantom.TelemetryTest.ClosedAdapter, elem(conn.adapter, 1)})
      end

      for {method, params} <- [
            {"tools/call", tool("async")},
            {"resources/read", %{"uri" => "myapp://settings"}}
          ] do
        id = "#{method} #{id}"
        post(id, method, params, before_call: closed)
        assert %{outcome: :cancelled, response_size: nil} = ended(ref, id)
        refute_ended(ref, id)
      end
    end

    test "a call whose response can't be started", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      reset = fn conn ->
        conn = put_in(conn.adapter, {Phantom.TelemetryTest.ResetAdapter, elem(conn.adapter, 1)})

        conn
        |> put_req_header("mcp-protocol-version", "2026-07-28")
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "async")
      end

      capture_log(fn ->
        params = Map.put(tool("async"), "_meta", modern_meta(%{}))
        post(id, "tools/call", params, before_call: reset)
        assert %{outcome: :cancelled} = ended(ref, id)
        refute_ended(ref, id)
      end)
    end

    test "a call whose response can't be encoded, without its values", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        post(id, "tools/call", tool("secret_term", %{"token" => "tok_s3cret"}))
        assert %{outcome: :exception, reason: %Protocol.UndefinedError{}} = event = ended(ref, id)
        refute inspect(event, limit: :infinity, printable_limit: :infinity) =~ "s3cret"
      end)
    end

    test "a call whose response can't be encoded", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        for {method, params} <- [
              {"tools/call", tool("binary_text")},
              {"resources/read", %{"uri" => "myapp://binary"}}
            ] do
          id = "#{method} #{id}"
          post(id, method, params)
          assert %{outcome: :exception, kind: :error, stacktrace: [_ | _]} = ended(ref, id)
          refute_ended(ref, id)
        end
      end)
    end

    test "each call of a batch, which are all answered", %{ref: ref, id: id} do
      calls = [
        {"slow #{id}", "tools/call", tool("async")},
        {"quick #{id}", "ping", %{}},
        {"last #{id}", "tools/call", tool("async")}
      ]

      batch =
        for {id, method, params} <- calls,
            do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

      :post
      |> conn("/mcp", JSON.encode!(batch))
      |> put_req_header("content-type", "application/json")
      |> call(%{router: Router})

      for {id, _method, _params} <- calls do
        assert_receive {:response, ^id, "message", %{result: _}}, @wait
        assert %{outcome: :ok} = ended(ref, id)
      end
    end

    test "a handler that throws, and isn't answered", %{ref: ref, id: id} do
      capture_log(fn ->
        stream = post(id, "tools/call", tool("throws"))
        event = ended(ref, id)
        assert %{outcome: :exception, kind: :throw, reason: :ball, error_code: nil} = event

        Phantom.Session.finish(stream)
        refute_ended(ref, id)
      end)
    end

    test "a handler that throws, when the session hears it only as its stream closes",
         %{ref: ref, id: id} do
      Process.register(self(), :telemetry_test_late)

      capture_log(fn ->
        stream = post(id, "tools/call", tool("throws_late"))
        assert_receive {:thrower, worker, relay}, @wait

        # The relay holds on to what it's sent, until the stream is closing.
        :erlang.suspend_process(relay)
        send(worker, :throw)
        assert %{outcome: :exception, kind: :throw} = ended(ref, id)

        Phantom.Session.finish(stream)
        refute_ended(ref, id)

        :erlang.resume_process(relay)
        refute_ended(ref, id)
        refute Process.alive?(stream)
      end)
    end

    test "a handler that fails as its stream closes, once, and answers no more",
         %{ref: ref, id: id} do
      for {name, kind} <- [{"throws", :throw}, {"boom", :error}] do
        id = "#{name} #{id}"
        :telemetry.attach(id, @exception, &__MODULE__.close_stream/4, {id, self()})
        on_exit(fn -> :telemetry.detach(id) end)

        capture_log(fn ->
          post(id, "tools/call", tool(name))
          assert %{outcome: :exception, kind: ^kind} = ended(ref, id)

          assert_receive {:stream_closed, ^id, worker}, @wait
          monitor_ref = Process.monitor(worker)
          send(worker, :continue)
          assert_receive {:DOWN, ^monitor_ref, :process, ^worker, :shutdown}, @wait
          refute_ended(ref, id)
        end)
      end
    end

    test "a tool called with Phantom.Test", %{ref: ref} do
      %{id: session_id} = session = Phantom.Test.build_session(Router)

      for {name, outcome, min} <- [
            {:slow_error, :tool_error, 200},
            {:async, :ok, 50},
            {:boom, :exception, 0}
          ] do
        name = to_string(name)
        Phantom.Test.call_tool(session, name, %{})

        assert_receive {[:phantom, :dispatch, last], ^ref, %{duration: duration},
                        %{name: ^name, session_id: ^session_id} = meta}
                       when last in [:stop, :exception]

        assert meta.outcome == outcome
        assert System.convert_time_unit(duration, :native, :millisecond) >= min

        refute_received {@stop, ^ref, _, %{name: ^name, session_id: ^session_id}}
        refute_received {@exception, ^ref, _, %{name: ^name, session_id: ^session_id}}
      end
    end

    @tag :capture_log
    test "a handler of the event that raises doesn't fail the request", %{ref: ref, id: id} do
      :telemetry.attach(id, @stop, &__MODULE__.raise_for/4, id)
      on_exit(fn -> :telemetry.detach(id) end)

      post(id, "tools/call", tool("ok"))
      assert_receive {:conn, %{status: 200, resp_body: body}}, @wait
      assert [json] = sse_data(body)
      assert %{"result" => %{"content" => [%{"text" => "héllo"}]}} = JSON.decode!(json)
      assert %{outcome: :ok} = ended(ref, id)
    end
  end

  def raise_for(_event, _measurements, %{request_id: id}, id), do: raise("bad handler")
  def raise_for(_event, _measurements, _meta, _id), do: :ok

  # Runs in the tool's process, which must outlive the stream until the event is out.
  def close_stream(_event, _measurements, %{request_id: id, session: session}, {id, test_pid}) do
    monitor_ref = Process.monitor(session.pid)
    Phantom.Session.finish(session)
    receive do: ({:DOWN, ^monitor_ref, :process, _pid, _reason} -> :ok)
    send(test_pid, {:stream_closed, id, self()})
    receive do: (:continue -> :ok)
  end

  def close_stream(_event, _measurements, _meta, _config), do: :ok

  describe "trace" do
    test "comes from the client's traceparent", %{ref: ref, id: id} do
      ids = ["a #{id}", "b #{id}"]

      for id <- ids,
          do: modern(id, "tools/call", tool("ok"), meta: %{"traceparent" => @traceparent})

      [a, b] = Enum.map(ids, &ended(ref, &1))

      for event <- [a, b] do
        assert %{trace_id: @trace_id, parent_span_id: @parent_id, trace_origin: :client} = event
        assert event.span_id =~ ~r/\A[0-9a-f]{16}\z/
      end

      assert a.span_id != b.span_id
      assert a.session_id != b.session_id
    end

    test "is generated for a missing or malformed traceparent", %{ref: ref, id: id} do
      zeros = String.duplicate("0", 32)

      traceparents = [
        nil,
        "",
        42,
        "nonsense",
        String.upcase(@traceparent),
        "ff-#{@trace_id}-#{@parent_id}-01",
        "00-#{zeros}-#{@parent_id}-01",
        "00-#{@trace_id}-#{String.slice(zeros, 0, 16)}-01",
        @traceparent <> "-more"
      ]

      for {traceparent, index} <- Enum.with_index(traceparents) do
        id = "#{index} #{id}"
        modern(id, "tools/call", tool("ok"), meta: %{"traceparent" => traceparent})
        event = ended(ref, id)

        assert %{trace_origin: :generated, parent_span_id: nil} = event
        assert event.trace_id =~ ~r/\A[0-9a-f]{32}\z/
        assert event.trace_id != @trace_id
        assert event.span_id =~ ~r/\A[0-9a-f]{16}\z/
      end
    end

    test "accepts a later traceparent version with more fields", %{ref: ref, id: id} do
      traceparent = "01-#{@trace_id}-#{@parent_id}-01-more"
      modern(id, "tools/call", tool("ok"), meta: %{"traceparent" => traceparent})
      assert %{trace_id: @trace_id, trace_origin: :client} = ended(ref, id)
    end

    test "comes from OpenTelemetry's current span", %{ref: ref, id: id} do
      post(id, "tools/call", tool("ok"), before_call: &with_span(&1, 0xABC, 0xDEF))

      assert %{
               trace_id: "00000000000000000000000000000abc",
               span_id: "0000000000000def",
               parent_span_id: nil,
               trace_origin: :opentelemetry
             } = ended(ref, id)
    end

    test "uses the current span of the client's trace, and not another's", %{ref: ref, id: id} do
      params = Map.put(tool("ok"), "_meta", %{"traceparent" => @traceparent})
      trace_id = String.to_integer(@trace_id, 16)

      post(id, "tools/call", params, before_call: &with_span(&1, trace_id, 0xDEF))

      assert %{
               trace_id: @trace_id,
               span_id: "0000000000000def",
               parent_span_id: @parent_id,
               trace_origin: :client
             } = ended(ref, id)

      id = "other #{id}"
      post(id, "tools/call", params, before_call: &with_span(&1, 0xABC, 0xDEF))
      assert %{trace_id: @trace_id, trace_origin: :client, span_id: span_id} = ended(ref, id)
      assert span_id != "0000000000000def"
    end
  end

  defp with_span(conn, trace_id, span_id) do
    :otel_tracer.set_current_span(:otel_tracer.from_remote_span(trace_id, span_id, 1))
    conn
  end

  describe "client_info and protocol_version" do
    test "of an initialized session", %{ref: ref, id: id} do
      session_id = initialize(id)
      expected = %{name: "Ada's client", version: "2.1"}

      assert %{client_info: ^expected, protocol_version: "2025-11-25", outcome: :ok} =
               ended(ref, "initialize #{id}")

      post(id, "tools/call", tool("ok"), session_id: session_id)

      assert %{client_info: ^expected, protocol_version: "2025-11-25", session_id: ^session_id} =
               ended(ref, id)
    end

    test "of a stateless request", %{ref: ref, id: id} do
      modern(id, "tools/call", tool("ok"),
        meta: %{"io.modelcontextprotocol/clientInfo" => @client}
      )

      assert %{client_info: %{name: "Ada's client", version: "2.1"}} = event = ended(ref, id)
      assert event.protocol_version == "2026-07-28"
    end

    test "are nil when none was given, or it isn't usable", %{ref: ref, id: id} do
      initialize(id, nil)
      assert %{client_info: nil} = ended(ref, "initialize #{id}")

      for {client, index} <- Enum.with_index([nil, "text", %{}, %{"name" => 1}]) do
        id = "#{index} #{id}"

        modern(id, "tools/call", tool("ok"),
          meta: %{"io.modelcontextprotocol/clientInfo" => client}
        )

        assert %{client_info: nil} = ended(ref, id)
      end
    end

    test "copies the client's strings out of the request", %{ref: ref, id: id} do
      long = &String.duplicate(&1, 100)
      client = %{"name" => long.("n"), "version" => long.("v")}

      message = %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" =>
          "secret"
          |> tool(%{"region" => long.("r"), "rest" => String.duplicate("x", 10_000)})
          |> Map.put("_meta", modern_meta(%{"io.modelcontextprotocol/clientInfo" => client}))
      }

      :post
      |> conn("/mcp", JSON.encode!(message))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", "2026-07-28")
      |> put_req_header("mcp-method", "tools/call")
      |> put_req_header("mcp-name", "secret")
      |> call(%{router: Router})

      event = ended(ref, id)
      assert event.client_info == %{name: long.("n"), version: long.("v")}

      # A string left as it was decoded holds the whole body.
      assert :binary.referenced_byte_size(event.params["arguments"]["region"]) > 10_000
      assert :binary.referenced_byte_size(event.client_info.name) == 100
      assert :binary.referenced_byte_size(event.client_info.version) == 100
    end
  end

  describe "response_size" do
    test "is the size of the JSON in an SSE reply", %{ref: ref, id: id} do
      post(id, "tools/call", tool("ok"))
      assert_receive {:conn, %{resp_body: body}}, @wait
      assert [json] = sse_data(body)
      assert %{response_size: size} = ended(ref, id)
      assert size == byte_size(json)
    end

    test "is the size of a plain JSON reply", %{ref: ref, id: id} do
      # A JSON-RPC error that sets the HTTP status isn't sent as SSE.
      modern(id, "tasks/get", %{"taskId" => "t"}, router: PlainRouter)
      assert_receive {:conn, %{status: 404} = conn}, @wait
      assert ["application/json" <> _] = get_resp_header(conn, "content-type")
      assert %{response_size: size, outcome: :jsonrpc_error} = ended(ref, id)
      assert size == byte_size(conn.resp_body)
    end
  end

  describe "stdio" do
    setup do
      {:ok, input} = MockIO.start_link()
      {:ok, output} = MockIO.start_link()
      start_supervised!({Phantom.Stdio, router: Router, input: input, output: output, log: false})
      %{input: input, output: output}
    end

    test "emits for each kind of answer, with the line's size", ctx do
      for {name, outcome} <- [ok: :ok, boom: :exception, unknown: :jsonrpc_error, async: :ok] do
        id = "#{name} #{ctx.id}"

        message = %{
          jsonrpc: "2.0",
          id: id,
          method: "tools/call",
          params: tool(to_string(name))
        }

        MockIO.push_input(ctx.input, JSON.encode!(message) <> "\n")
        line = ctx.output |> MockIO.await_output() |> String.trim_trailing("\n")

        assert %{outcome: ^outcome, response_size: size} = ended(ctx.ref, id)
        assert size == if(outcome != :exception, do: byte_size(line))
      end

      id = "resource #{ctx.id}"

      message = %{
        jsonrpc: "2.0",
        id: id,
        method: "resources/read",
        params: %{uri: "myapp://broken/42"}
      }

      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        MockIO.push_input(ctx.input, JSON.encode!(message) <> "\n")
        assert %{outcome: :exception, name: "myapp://broken/{id}"} = ended(ctx.ref, id)

        id = "binary #{ctx.id}"
        message = %{message | id: id, params: %{uri: "myapp://binary"}}
        MockIO.push_input(ctx.input, JSON.encode!(message) <> "\n")
        assert %{outcome: :exception, name: "myapp://binary"} = ended(ctx.ref, id)
        refute_ended(ctx.ref, id)
      end)
    end
  end

  describe "params" do
    test "never hold a redacted value", %{ref: ref, id: id} do
      args = %{"token" => "tok_s3cret", "region" => "eu"}
      post(id, "tools/call", tool("secret", args))

      event = ended(ref, id)
      assert event.params["arguments"] == %{"token" => "**redacted**", "region" => "eu"}
      refute all(event) =~ "s3cret"
    end

    test "leave out _meta, with the baggage in it", %{ref: ref, id: id} do
      modern(id, "tools/call", tool("ok"),
        meta: %{
          "traceparent" => @traceparent,
          "baggage" => "user=bag_s3cret",
          "io.modelcontextprotocol/clientInfo" => @client
        }
      )

      event = ended(ref, id)
      assert event.params == tool("ok")

      assert %{
               client_info: %{name: "Ada's client"},
               trace_id: @trace_id,
               parent_span_id: @parent_id
             } = event

      refute all(event) =~ "s3cret"
    end

    test "never hold a client's answer to an elicitation", %{ref: ref, id: id} do
      params =
        Map.put(tool("ok"), "inputResponses", %{
          "elicitation" => %{"action" => "accept", "content" => %{"color" => "answer_s3cret"}},
          "declined" => %{"action" => "decline"},
          "odd" => "odd_s3cret"
        })

      modern(id, "tools/call", params)
      event = ended(ref, id)
      refute all(event) =~ "s3cret"
      assert %{"action" => "accept"} = event.params["inputResponses"]["elicitation"]
      assert event.params["inputResponses"]["declined"] == %{"action" => "decline"}
    end

    test "never hold a webhook's secret or what's in its URL", %{ref: ref, id: id} do
      delivery = %{
        "mode" => "webhook",
        "url" => "https://user:url_s3cret@example.com/path_s3cret?token=query_s3cret",
        "secret" => "wh_s3cret"
      }

      params = %{"name" => "changed", "arguments" => %{}, "delivery" => delivery}
      modern(id, "events/subscribe", params)
      event = ended(ref, id)
      refute all(event) =~ "s3cret"
      assert %{"delivery" => %{"url" => "example.com"}} = event.params
    end
  end

  describe "a resource's URI" do
    test "is in the params, and its template is the name", %{ref: ref, id: id} do
      for {uri, template} <- [
            {"myapp://orders/order-xyz", "myapp://orders/{id}"},
            {"myapp://async/order-xyz", "myapp://async/{id}"}
          ] do
        id = "#{template} #{id}"
        post(id, "resources/read", %{"uri" => uri})
        event = ended(ref, id)
        assert %{name: ^template, params: %{"uri" => ^uri}, outcome: :ok} = event
      end
    end

    test "names the event when reading it raises", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        post(id, "resources/read", %{"uri" => "myapp://broken/order-xyz"})
        event = ended(ref, id)
        assert %{name: "myapp://broken/{id}", outcome: :exception} = event
        assert %{params: %{"uri" => "myapp://broken/order-xyz"}} = event
        assert %{kind: :error, stacktrace: [_ | _], request: %{}, session: %{}} = event
      end)
    end

    test "is named without routing the read again", %{ref: ref, id: id} do
      Process.flag(:trap_exit, true)

      start = [:plug, :router_dispatch, :start]
      stop = [:plug, :router_dispatch, :stop]
      exception = [:plug, :router_dispatch, :exception]
      plug_ref = :telemetry_test.attach_event_handlers(self(), [start, stop, exception])
      on_exit(fn -> :telemetry.detach(plug_ref) end)

      capture_log(fn ->
        for {kind, last} <- [{"orders", stop}, {"async", stop}, {"broken", exception}] do
          uri = "myapp://#{kind}/#{System.unique_integer([:positive])}"
          id = "#{kind} #{id}"
          post(id, "resources/read", %{"uri" => uri})
          ended(ref, id)

          for event <- [start, last] do
            assert_receive {^event, ^plug_ref, _, %{conn: %{assigns: %{uri: ^uri}}}}
          end

          refute_received {_event, ^plug_ref, _, %{conn: %{assigns: %{uri: ^uri}}}}
        end
      end)
    end

    test "is the name when it has no parameters", %{ref: ref, id: id} do
      post(id, "resources/read", %{"uri" => "myapp://settings"})

      assert %{name: "myapp://settings", params: %{"uri" => "myapp://settings"}} =
               ended(ref, id)
    end

    test "is named by its scheme when nothing matches", %{ref: ref, id: id} do
      for {uri, expected} <- [
            {"myapp://people/ada@example.com", "myapp://"},
            {"other://people/ada@example.com", "other://"},
            {"not a uri ada@example.com", nil}
          ] do
        id = "#{inspect(uri)} #{id}" |> :erlang.phash2() |> to_string()
        params = %{"uri" => uri}
        post(id, "resources/read", params)
        event = ended(ref, id)
        assert %{name: ^expected, params: ^params} = event
      end
    end

    test "is recorded the same way for other methods that take one", %{ref: ref, id: id} do
      session_id = "session #{id}"

      :get
      |> conn("/mcp")
      |> put_req_header("content-type", "event-stream/sse")
      |> call(%{router: Router, session_id: session_id, listener: nil})

      assert_receive {:plug_conn, :sent}, @wait
      params = %{"uri" => "myapp://orders/order-xyz"}

      for method <- ["resources/directory/read", "resources/subscribe", "resources/unsubscribe"] do
        id = "#{method} #{id}"
        post(id, method, params, session_id: session_id)
        assert %{name: "myapp://orders/{id}", params: ^params} = ended(ref, id)
      end
    end

    test "is in the params of a client that listens to it", %{ref: ref, id: id} do
      uris = ["myapp://orders/order-xyz", "myapp://settings", "unknown://x/order-xyz"]
      params = %{"notifications" => %{"resourceSubscriptions" => uris}}
      stream = modern(id, "subscriptions/listen", params)

      assert_receive {:response, nil, "message",
                      %{method: "notifications/subscriptions/acknowledged"}},
                     @wait

      Phantom.Session.finish(stream)
      assert %{outcome: :cancelled, name: nil, params: ^params} = ended(ref, id)
    end
  end

  describe "task" do
    test "is the one a response answers with", %{ref: ref, id: id} do
      for {method, params, task_id} <- [
            {"tools/call", tool("start_task"), "task-1"},
            {"tasks/get", %{"taskId" => "task-2"}, "task-2"},
            {"tasks/cancel", %{"taskId" => "task-3"}, "task-3"},
            {"tasks/update", %{"taskId" => "task-4", "inputResponses" => %{}}, "task-4"}
          ] do
        id = "#{method} #{id}"
        modern(id, method, params)
        assert %{task: %{id: ^task_id, status: :working}, outcome: :ok} = ended(ref, id)
      end
    end

    test "emits when its state is pushed to the client", %{ref: ref, id: id} do
      task_id = "pushed #{id}"

      stream =
        modern(id, "subscriptions/listen", %{"notifications" => %{"taskIds" => [task_id]}},
          meta: %{"traceparent" => @traceparent}
        )

      assert_receive {:response, nil, "message",
                      %{method: "notifications/subscriptions/acknowledged"}},
                     @wait

      Phantom.Tracker.notify_task_updated(task_id)
      assert_receive {@task_sent, ^ref, _, %{task_id: ^task_id} = event}, @wait

      assert %{status: :working, trace_id: @trace_id, trace_origin: :client} = event
      assert is_binary(event.session_id)
      Phantom.Session.finish(stream)
    end
  end

  describe "the mcp-session-id header" do
    test "of a 2026-07-28 client is told apart from the session that Phantom makes",
         %{ref: ref, id: id} do
      header = "header #{id}"
      ids = ["a #{id}", "b #{id}"]
      for id <- ids, do: modern(id, "tools/call", tool("ok"), session_id: header)

      assert [%{mcp_session_id: ^header} = a, %{mcp_session_id: ^header} = b] =
               Enum.map(ids, &ended(ref, &1))

      # It names no session: one client could give another's.
      assert Enum.uniq([header, a.session_id, b.session_id]) ==
               [header, a.session_id, b.session_id]

      assert Phantom.SessionMeta.get(header) == nil
      assert_receive {:conn, conn}, @wait
      assert get_resp_header(conn, "mcp-session-id") == []
    end

    test "is nil when that client sends none, or an empty one", %{ref: ref, id: id} do
      modern("none #{id}", "tools/call", tool("ok"))
      assert %{mcp_session_id: nil} = ended(ref, "none #{id}")
      modern("empty #{id}", "tools/call", tool("ok"), session_id: "")
      assert %{mcp_session_id: nil} = ended(ref, "empty #{id}")
    end

    test "is nil on the older protocol, whose session has that ID", %{ref: ref, id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("ok"), session_id: session_id)
      assert %{session_id: ^session_id, mcp_session_id: nil} = ended(ref, id)
    end

    test "is in the events of a call that raises and of an elicitation", %{ref: ref, id: id} do
      modern("boom #{id}", "tools/call", tool("boom"), session_id: "header")
      assert %{outcome: :exception, mcp_session_id: "header"} = ended(ref, "boom #{id}")
      modern("ask #{id}", "tools/call", tool("ask_briefly"), session_id: "header")
      assert %{mcp_session_id: "header"} = requested(ref, "ask #{id}")
    end
  end

  describe "the principal" do
    test "is the one that connect/2 set, or nil", %{ref: ref, id: id} do
      modern("ada #{id}", "tools/call", tool("ok"), principal: "user:ada")
      assert %{principal: "user:ada"} = ended(ref, "ada #{id}")
      modern("boom #{id}", "tools/call", tool("boom"), principal: "user:ada")
      assert %{outcome: :exception, principal: "user:ada"} = ended(ref, "boom #{id}")
      modern("none #{id}", "tools/call", tool("ok"))
      assert %{principal: nil} = ended(ref, "none #{id}")
    end
  end

  describe "the error_message" do
    test "is the text that a tool or Phantom answered with", %{ref: ref, id: id} do
      modern("tool #{id}", "tools/call", tool("slow_error"))
      assert %{outcome: :tool_error, error_message: "failed"} = ended(ref, "tool #{id}")
      modern("text #{id}", "tools/call", tool("text_error"))
      assert %{outcome: :jsonrpc_error, error_message: "just text"} = ended(ref, "text #{id}")
      modern("unknown #{id}", "tools/call", tool("missing"))

      assert %{outcome: :jsonrpc_error, error_message: "" <> message} =
               ended(ref, "unknown #{id}")

      assert message != ""
    end

    test "is nil for a call that worked, and one that raised", %{ref: ref, id: id} do
      modern("ok #{id}", "tools/call", tool("ok"))
      assert %{outcome: :ok, error_message: nil} = ended(ref, "ok #{id}")
      modern("boom #{id}", "tools/call", tool("boom"))
      assert %{outcome: :exception, error_message: nil} = ended(ref, "boom #{id}")
    end
  end

  describe "an elicitation under the older protocol" do
    test "emits when it's requested and resolved", %{ref: ref, id: id} do
      session_id = initialize(id)

      for {reply, outcome} <- [
            {%{"result" => %{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}},
             :accepted},
            {%{"result" => %{"action" => "decline"}}, :declined},
            {%{"result" => %{"action" => "cancel"}}, :cancelled},
            {%{"error" => %{"code" => -32603, "message" => "error_s3cret"}}, :error}
          ] do
        id = "#{outcome} #{id}"
        post(id, "tools/call", tool("ask"), session_id: session_id)
        requested = requested(ref, id)

        assert %{
                 mode: :form,
                 message: "Which color?",
                 fields: [%{name: "color", type: :string}, %{name: "count", type: :integer}],
                 url_host: nil,
                 timeout_ms: 300_000,
                 call: %{request_id: ^id, name: "ask"},
                 session_id: ^session_id,
                 client_info: %{name: "Ada's client", version: "2.1"},
                 protocol_version: "2025-11-25",
                 trace_origin: :generated
               } = requested

        assert DateTime.diff(requested.expires_at, DateTime.utc_now()) in 290..302

        elicitation_id = requested.elicitation_id

        assert_receive {:response, ^elicitation_id, "message",
                        %{"method" => "elicitation/create"}},
                       @wait

        answer_elicitation(session_id, elicitation_id, reply)
        assert %{outcome: ^outcome, duration: duration} = resolved = resolved(ref, elicitation_id)
        assert duration > 0

        event = ended(ref, id)
        assert event.trace_id == requested.trace_id
        for event <- [requested, resolved], do: refute(all(event) =~ "s3cret")
      end
    end

    test "is resolved once, by its timeout", %{ref: ref, id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("ask_briefly"), session_id: session_id)
      assert %{timeout_ms: 20, elicitation_id: elicitation_id} = requested(ref, id)
      assert %{outcome: :timeout} = resolved(ref, elicitation_id)

      answer_elicitation(session_id, elicitation_id, %{"result" => %{"action" => "accept"}})
      refute_receive {@resolved, ^ref, _, %{elicitation_id: ^elicitation_id}}
      assert %{outcome: :ok} = ended(ref, id)
    end

    test "reports only the host of a URL", %{ref: ref, id: id} do
      session_id = initialize(id)
      post(id, "tools/call", tool("ask_url"), session_id: session_id)
      requested = requested(ref, id)

      assert %{mode: :url, url_host: "login.example.com", fields: [], message: "Sign in"} =
               requested

      refute all(requested) =~ "s3cret"
      refute all(requested) =~ "oauth"

      answer_elicitation(session_id, requested.elicitation_id, %{
        "result" => %{"action" => "accept"}
      })

      assert %{outcome: :accepted} = resolved(ref, requested.elicitation_id)
    end
  end

  describe "an elicitation under 2026-07-28" do
    test "emits when the handler suspends and resumes", %{ref: ref, id: id} do
      for {response, outcome} <- [
            {%{"action" => "accept", "content" => %{"color" => "answer_s3cret"}}, :accepted},
            {%{"action" => "decline"}, :declined},
            {%{"action" => "cancel"}, :cancelled}
          ] do
        id = "#{outcome} #{id}"

        modern(id, "tools/call", tool("ask"),
          meta: %{
            "traceparent" => @traceparent,
            "io.modelcontextprotocol/clientInfo" => @client
          }
        )

        requested = requested(ref, id)

        assert %{
                 mode: :form,
                 message: "Which color?",
                 fields: [%{name: "color", type: :string}, %{name: "count", type: :integer}],
                 timeout_ms: 300_000,
                 expires_at: %DateTime{},
                 call: %{request_id: ^id, name: "ask"},
                 client_info: %{name: "Ada's client", version: "2.1"},
                 protocol_version: "2026-07-28",
                 trace_id: @trace_id,
                 trace_origin: :client
               } = requested

        assert %{outcome: :input_required} = ended(ref, id)
        assert_receive {:response, ^id, "message", %{result: %{requestState: token}}}, @wait

        follow_up = "follow-up #{id}"

        modern(
          follow_up,
          "tools/call",
          Map.merge(tool("ask"), %{
            "requestState" => token,
            "inputResponses" => %{"elicitation" => response}
          })
        )

        assert %{outcome: ^outcome, duration: duration} =
                 resolved = resolved(ref, requested.elicitation_id)

        assert duration > 0
        assert %{outcome: :ok} = ended(ref, follow_up)
        for event <- [requested, resolved], do: refute(all(event) =~ "s3cret")
      end
    end

    test "a call that raises after the answer ends the follow-up", %{ref: ref, id: id} do
      capture_log(fn ->
        modern(id, "tools/call", tool("ask_badly"))
        assert %{outcome: :input_required} = ended(ref, id)
        assert_receive {:response, ^id, "message", %{result: %{requestState: token}}}, @wait

        follow_up = "follow-up #{id}"
        answers = %{"elicitation" => %{"action" => "accept", "content" => %{}}}
        params = Map.merge(tool("ask_badly"), %{"requestState" => token})
        params = Map.put(params, "inputResponses", answers)
        modern(follow_up, "tools/call", params, meta: %{"traceparent" => @traceparent})

        assert %{outcome: :exception, trace_id: @trace_id} = ended(ref, follow_up)
        refute_ended(ref, id)
        refute_ended(ref, follow_up)
      end)
    end

    test "is resolved by its timeout", %{ref: ref, id: id} do
      modern(id, "tools/call", tool("ask_briefly"))
      assert %{timeout_ms: 20, elicitation_id: elicitation_id} = requested(ref, id)
      assert %{outcome: :timeout} = resolved(ref, elicitation_id)
    end

    test "that re-enters its handler is only a call that asks for input", %{ref: ref, id: id} do
      modern(id, "tools/call", tool("reenter"))
      assert %{outcome: :input_required} = ended(ref, id)
      refute_receive {@requested, ^ref, _, %{call: %{request_id: ^id}}}
    end
  end

  defp requested(ref, id) do
    assert_receive {@requested, ^ref, _, %{call: %{request_id: ^id}} = meta}, @wait
    meta
  end

  defp resolved(ref, elicitation_id) do
    assert_receive {@resolved, ^ref, %{duration: duration},
                    %{elicitation_id: ^elicitation_id} = meta},
                   @wait

    Map.put(meta, :duration, duration)
  end
end
