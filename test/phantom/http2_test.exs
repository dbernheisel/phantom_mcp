defmodule Phantom.HTTP2Test.Router do
  use Phantom.Router, name: "HTTP2Test", vsn: "1.0"

  require Phantom.Tool

  tool :report, description: "Answers when the test says so" do
    field :user, :string, required: true
  end

  resource "test:///exits", :exits, description: "Exits before it answers"

  def connect(session, conn) do
    send(conn.assigns.observer, {:connected, self(), session})
    {:ok, Phantom.Session.assign(session, :observer, conn.assigns.observer)}
  end

  def disconnect(session) do
    send(session.assigns.observer, {:disconnected, session.id})
    {:ok, session}
  end

  def exits(_params, _session), do: exit(:boom)

  def report(%{"user" => user}, session) do
    send(session.assigns.observer, {:started, user, self(), session})

    receive do
      :answer -> {:reply, Phantom.Tool.text("report of #{user}"), session}
      :answer_later -> {:noreply, session}
    end
  end
end

defmodule Phantom.HTTP2Test.Plug do
  import Plug.Conn

  alias Phantom.HTTP2Test.Router

  def init(opts), do: opts

  def call(conn, opts) do
    parser = Plug.Parsers.init(parsers: [:json], json_decoder: JSON)
    phantom = Phantom.Plug.init(router: Router, session_timeout: opts[:session_timeout])

    conn
    |> assign(:observer, opts[:observer])
    |> Plug.Parsers.call(parser)
    |> Phantom.Plug.call(phantom)
  end
end

defmodule Phantom.HTTP2Test do
  # An HTTP/2 server tells the process that serves a stream what the client does to
  # it. Bandit does so in messages, which it reads only when that process writes.
  use ExUnit.Case, async: true

  alias Phantom.Session
  alias Phantom.Tracker

  @modern "2026-07-28"
  @legacy "2025-06-18"
  # Far longer than a test waits, so a stream that ends didn't end by its timeout.
  @session_timeout to_timeout(minute: 5)
  @ends_soon to_timeout(millisecond: 50)
  @wait to_timeout(second: 3)
  @window 65_535

  @moduletag :capture_log
  @moduletag session_timeout: @session_timeout

  setup context do
    {:ok, port: listen(context.server, context)}
  end

  for server <- [Bandit, Plug.Cowboy],
      {stream, version} <- [tool: @modern, tool: @legacy, listen: @modern, get: @legacy] do
    describe "over HTTP/2 to #{inspect(server)}, a #{stream} stream (#{version})" do
      @describetag server: server, stream: stream, version: version

      test "sends more than the client's window", context do
        # This client updates its window once it's half used.
        client = connect(context, receive_window_update_threshold: div(@window, 2))
        {client, request} = open(client, context)

        send_events(client, request, 30, String.duplicate("x", 10_000))
      end

      test "sends hundreds of events to a client that updates its window for each", context do
        client = connect(context, receive_window_update_threshold: @window)
        {client, request} = open(client, context)

        send_events(client, request, 300, "x")
      end

      test "ends when the client resets it", context do
        {client, request} = context |> connect() |> open(context)
        monitors = monitor(request, context)

        reset(client, request)

        assert_down(monitors)
      end

      test "ends when the client resets it after some events", context do
        {client, request} = context |> connect() |> open(context)
        client = send_events(client, request, 3, "x")
        monitors = monitor(request, context)

        reset(client, request)

        assert_down(monitors)
      end

      test "ends for the client when the session finishes", context do
        {client, request} = context |> connect() |> open(context)

        Session.finish(request.session)

        client = until(client, &done?(&1, request))
        assert %{status: 200, error: nil} = client.responses[request.ref]
      end
    end
  end

  for version <- [@modern, @legacy] do
    @tag server: Bandit, stream: :tool, version: version
    test "a reset cancels the request and disconnects the session once (#{version})", context do
      telemetry = :telemetry_test.attach_event_handlers(self(), [[:phantom, :dispatch, :stop]])
      on_exit(fn -> :telemetry.detach(telemetry) end)
      {client, %{session: %{id: id}} = request} = context |> connect() |> open(context)
      monitors = monitor(request, context)

      reset(client, request)

      assert_down(monitors)

      assert_received {[:phantom, :dispatch, :stop], ^telemetry, _measurements,
                       %{session_id: ^id, outcome: :cancelled}}

      assert_received {:disconnected, ^id}
      refute_received {:disconnected, ^id}
      assert Tracker.in_flight(id, 1) == nil
    end
  end

  @tag server: Bandit, stream: :get, version: @legacy
  test "a reset untracks the session's stream", context do
    {client, request} = context |> connect() |> open(context)
    assert [_stream] = Tracker.list_session_streams(request.session.id)
    monitors = monitor(request, context)

    reset(client, request)

    assert_down(monitors)
    assert Tracker.list_session_streams(request.session.id) == []
  end

  @tag server: Bandit, stream: :exits, version: @modern
  test "a request that crashes before it sends anything ends with an error", context do
    {client, request} = context |> connect() |> open(context)

    client = until(client, &done?(&1, request))

    assert %{status: 500} = client.responses[request.ref]
  end

  # Passes with any server that starts a process for each stream, as both do now.
  # It guards against one that serves the streams of a connection in one process, as
  # Bandit does the requests of an HTTP/1.1 connection.
  @tag server: Bandit, stream: :tool, version: @legacy, session_timeout: @ends_soon
  test "each request on a connection has a process, and gets only its own answer", context do
    {client, alice} = context |> connect() |> open(context, "alice")
    send(alice.worker, :answer_later)
    client = until(client, &done?(&1, alice))
    {client, bob} = open(client, context, "bob")
    assert alice.serving != bob.serving

    Session.respond(alice.session.pid, 1, Phantom.Tool.text("report of alice"))
    send(bob.worker, :answer)
    client = until(client, &done?(&1, bob))

    refute client.responses[alice.ref].body =~ "report of"
    refute client.responses[bob.ref].body =~ "alice"
    assert client.responses[bob.ref].body =~ "report of bob"
  end

  defp listen(Bandit, context) do
    options = [plug: plug(context), ip: {127, 0, 0, 1}, port: 0, startup_log: false]

    {:ok, {_ip, port}} =
      {Bandit, options} |> start_supervised!() |> ThousandIsland.listener_info()

    port
  end

  defp listen(Plug.Cowboy, context) do
    options = [ref: context.test, ip: {127, 0, 0, 1}, port: 0]
    start_supervised!({Plug.Cowboy, scheme: :http, plug: plug(context), options: options})
    :ranch.get_port(context.test)
  end

  defp plug(context),
    do: {Phantom.HTTP2Test.Plug, observer: self(), session_timeout: context.session_timeout}

  defp connect(context, options \\ []) do
    options =
      [protocols: [:http2], client_settings: [initial_window_size: @window]] ++ options

    {:ok, mint} = Mint.HTTP.connect(:http, "127.0.0.1", context.port, options)
    on_exit(fn -> Mint.HTTP.close(mint) end)
    %{mint: mint, responses: %{}}
  end

  # Returns once the server waits, with nothing left to do for the request.
  defp open(client, %{stream: stream, version: version}, user \\ "alice") do
    {method, headers, body} = request(stream, version, user)
    headers = [{"mcp-protocol-version", version}, {"accept", "text/event-stream"} | headers]
    {:ok, mint, ref} = Mint.HTTP.request(client.mint, method, "/mcp", headers, body)
    response = %{status: nil, body: "", done: false, error: nil}
    client = put_in(%{client | mint: mint}.responses[ref], response)

    assert_receive {:connected, serving, session}, @wait
    request = %{ref: ref, serving: serving, session: session, worker: nil}
    opened(stream, client, request, user)
  end

  defp opened(:tool, client, request, user) do
    assert_receive {:started, ^user, worker, session}, @wait
    {sync(client), %{request | worker: worker, session: session}}
  end

  defp opened(:listen, client, request, _user) do
    {until(client, &(&1.responses[request.ref].body =~ "acknowledged")), request}
  end

  defp opened(:get, client, request, _user) do
    {until(client, &(&1.responses[request.ref].status == 200)), request}
  end

  defp opened(:exits, client, request, _user), do: {client, request}

  defp request(:get, _version, _user), do: {"GET", [], nil}

  defp request(:tool, version, user) do
    params = %{name: "report", arguments: %{user: user}}
    post("tools/call", params, version, [{"mcp-name", "report"}])
  end

  defp request(:listen, version, _user) do
    post("subscriptions/listen", %{notifications: %{toolsListChanged: true}}, version, [])
  end

  defp request(:exits, version, _user) do
    post("resources/read", %{uri: "test:///exits"}, version, [{"mcp-name", "test:///exits"}])
  end

  defp post(method, params, version, headers) do
    params = Map.merge(params, meta(version))
    body = JSON.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    {"POST", [{"content-type", "application/json"}, {"mcp-method", method} | headers], body}
  end

  defp meta(@legacy), do: %{}

  defp meta(@modern) do
    %{
      _meta: %{
        "io.modelcontextprotocol/protocolVersion" => @modern,
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }
    }
  end

  # One at a time, so that the stream is idle when what the client answers to each
  # arrives.
  defp send_events(client, request, count, text) do
    Enum.reduce(1..count, client, fn n, client ->
      event = %{jsonrpc: "2.0", method: "notifications/test", params: %{text: text, n: n}}
      Session.notify(request.session.pid, event)

      client
      |> put_in([:responses, request.ref, :body], "")
      |> until(&(&1.responses[request.ref].body =~ ~s("n":#{n}) or done?(&1, request)))
      |> tap(
        &refute(done?(&1, request), "ended at event #{n}: #{inspect(&1.responses[request.ref])}")
      )
      |> sync()
    end)
  end

  # The server has read all that the client sent before this once it answers.
  defp sync(client) do
    {:ok, mint, ref} = Mint.HTTP2.ping(client.mint)
    client = put_in(%{client | mint: mint}.responses[ref], %{done: false})
    until(client, & &1.responses[ref].done)
  end

  defp reset(client, request) do
    {:ok, _mint} = Mint.HTTP2.cancel_request(client.mint, request.ref)
  end

  # Cowboy stops the process that serves a stream with an exit signal, so Phantom
  # can't stop the tool.
  defp monitor(request, %{server: Plug.Cowboy}),
    do: Enum.map([request.serving, request.session.pid], &Process.monitor/1)

  defp monitor(%{worker: nil} = request, _context),
    do: Enum.map([request.serving, request.session.pid], &Process.monitor/1)

  defp monitor(request, _context),
    do: Enum.map([request.serving, request.session.pid, request.worker], &Process.monitor/1)

  defp assert_down(monitors) do
    for monitor <- monitors, do: assert_receive({:DOWN, ^monitor, :process, _pid, _reason}, @wait)
  end

  defp done?(client, request), do: client.responses[request.ref].done

  defp until(client, fun) do
    if fun.(client) do
      client
    else
      assert_receive {:tcp, _socket, _data} = message, @wait
      {:ok, mint, events} = Mint.HTTP.stream(client.mint, message)
      events |> Enum.reduce(%{client | mint: mint}, &put_event/2) |> until(fun)
    end
  end

  defp put_event({:headers, _ref, _headers}, client), do: client

  defp put_event({:data, ref, data}, client),
    do: update_in(client.responses[ref].body, &(&1 <> data))

  defp put_event({:status, ref, status}, client),
    do: put_in(client.responses[ref].status, status)

  defp put_event({:error, ref, error}, client),
    do: update_in(client.responses[ref], &%{&1 | error: error, done: true})

  # `:done` or `:pong`.
  defp put_event({_done, ref}, client), do: put_in(client.responses[ref].done, true)
end
