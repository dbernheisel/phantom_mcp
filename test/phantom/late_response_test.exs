defmodule Phantom.LateResponseTest.Router do
  use Phantom.Router, name: "LateResponseTest", vsn: "1.0"

  require Phantom.Tool

  tool :report, description: "Answers when the test says so" do
    field :user, :string, required: true
  end

  @description "Answers before its request is recorded as open"
  resource "late:///now", :now, mime_type: "text/plain"

  # A resource's handler runs in the process that serves the request.
  def now(_params, session) do
    text = Phantom.Resource.text("now", uri: "late:///now", mime_type: "text/plain")
    Phantom.Session.respond(session, Phantom.Resource.response(text))
    {:noreply, session}
  end

  def connect(session, conn) do
    send(conn.assigns.observer, {:connected, self(), session.pid})
    {:ok, Phantom.Session.assign(session, :observer, conn.assigns.observer)}
  end

  def report(%{"user" => user}, session) do
    send(session.assigns.observer, {:started, user, self(), session})

    receive do
      :answer -> {:reply, Phantom.Tool.text("report of #{user}"), session}
      :answer_later -> {:noreply, session}
    end
  end
end

defmodule Phantom.LateResponseTest.Plug do
  import Plug.Conn

  alias Phantom.LateResponseTest.Router

  def init(opts), do: opts

  def call(conn, opts) do
    parser = Plug.Parsers.init(parsers: [:json], json_decoder: JSON)
    [timeout] = get_req_header(conn, "x-session-timeout")

    phantom = Phantom.Plug.init(router: Router, session_timeout: String.to_integer(timeout))

    conn
    |> assign(:observer, opts[:observer])
    |> Plug.Parsers.call(parser)
    |> Phantom.Plug.call(phantom)
  end
end

defmodule Phantom.LateResponseTest do
  # A connection's process serves one client after another when a proxy reuses
  # HTTP/1.1 connections. What a tool sends after its request has ended must
  # not reach the request that the process serves next.
  use ExUnit.Case, async: true

  alias Phantom.LateResponseTest.Router
  alias Phantom.Session

  @modern "2026-07-28"
  @legacy "2025-06-18"
  @batching "2025-03-26"
  @ends_soon to_timeout(millisecond: 50)
  @stays_open to_timeout(second: 30)
  @wait to_timeout(second: 3)

  # Bandit serves every request of a connection in one process, and Cowboy
  # starts a process for each request.
  for server <- [Bandit, Plug.Cowboy] do
    describe "over one HTTP/1.1 connection to #{inspect(server)}" do
      @describetag server: server

      setup :connect

      for version <- [@modern, @legacy],
          kind <- [:respond, :respond_error, :progress, :notify, :log, :finish],
          # A legacy log goes to the session's GET stream, not to `session.pid`.
          {version, kind} != {@legacy, :log} do
        @version version
        @kind kind
        test "the next request doesn't get a late #{kind} (#{version})", %{socket: socket} do
          %{session: alice} = timed_out_request(socket, @version)

          bob = answered_after(socket, @version, fn -> late(@kind, alice) end)

          refute bob =~ "alice"
          assert bob =~ "report of bob"
        end
      end

      test "each request is served on the connection, and the second gets only its answer",
           %{socket: socket} do
        %{session: alice, response: timed_out} = timed_out_request(socket, @legacy)

        bob = answered_after(socket, @legacy, fn -> late(:respond, alice) end)

        assert [_status_and_headers, body] = String.split(bob, "\r\n\r\n", parts: 2)

        assert [data] =
                 for("data: {" <> json <- String.split(body, ["\r\n", "\n"]), do: "{" <> json)

        assert %{"id" => 1, "result" => %{"content" => [%{"text" => "report of bob"}]}} =
                 JSON.decode!(data)

        refute String.downcase(timed_out <> bob) =~ "connection: close"

        assert answered_after(socket, @legacy, fn -> :ok end, "carol") =~ "report of carol"
      end

      test "the next request doesn't get a late respond to a cancelled one", %{socket: socket} do
        post(socket, "alice", @legacy, @stays_open)
        assert_receive {:started, "alice", _worker, alice}, @wait
        cancel(socket, alice)
        refute response(socket) =~ "report of"

        bob = answered_after(socket, @legacy, fn -> late(:respond, alice) end)

        refute bob =~ "alice"
        assert bob =~ "report of bob"
      end

      test "the next request doesn't get what is sent to the pid that connect/2 saw",
           %{socket: socket} do
        %{connect_pid: pid} = timed_out_request(socket, @legacy)

        bob = answered_after(socket, @legacy, fn -> late(:respond, pid) end)

        refute bob =~ "alice"
        assert bob =~ "report of bob"
      end

      test "the next request doesn't get what is sent to the pid that Phantom.Tracker had",
           %{socket: socket} do
        post(socket, "alice", @legacy, @ends_soon)
        assert_receive {:started, "alice", _worker, alice}, @wait
        tracked = Phantom.Tracker.in_flight(alice.id, alice.request.id)
        assert is_pid(tracked)
        response(socket)

        bob = answered_after(socket, @legacy, fn -> late(:respond, tracked) end)

        refute bob =~ "alice"
        assert bob =~ "report of bob"
      end

      test "session.pid ends with the response", %{socket: socket} do
        post(socket, "alice", @legacy, @stays_open)
        assert_receive {:started, "alice", worker, alice}, @wait
        monitor = Process.monitor(alice.pid)
        send(worker, :answer)
        assert response(socket) =~ "report of alice"

        assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, @wait
      end

      @tag :capture_log
      test "session.pid ends with the process that serves the request", %{socket: socket} do
        post(socket, "alice", @legacy, @stays_open)
        assert_receive {:connected, serving, _pid}, @wait
        assert_receive {:started, "alice", _worker, alice}, @wait
        assert alice.pid != serving
        monitor = Process.monitor(alice.pid)
        Process.exit(serving, :kill)

        assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, @wait
      end
    end
  end

  @tag server: Bandit
  test "Bandit serves the requests of a connection in one process", context do
    {:ok, socket: socket} = connect(context)
    %{serving: serving} = timed_out_request(socket, @legacy)

    answered_after(socket, @legacy, fn -> :ok end)

    assert_received {:connected, ^serving, _pid}
  end

  describe "while a response is open" do
    @describetag server: Bandit

    setup :connect

    for version <- [@modern, @legacy], kind <- [:respond, :respond_error] do
      @version version
      @kind kind
      test "drops a #{kind} with an ID the client didn't send (#{version})", %{socket: socket} do
        post(socket, "alice", @version, @stays_open)
        assert_receive {:started, "alice", worker, alice}, @wait

        # The client sent the integer 1.
        for id <- [2, "1"], do: answer(@kind, alice.pid, id, "someone else's")
        send(worker, :answer)

        assert [%{"id" => 1, "result" => %{"content" => [%{"text" => "report of alice"}]}}] =
                 socket |> response() |> answers()
      end
    end

    test "writes an answer sent before the request was recorded", %{socket: socket} do
      post(socket, "resources/read", %{uri: "late:///now"}, @legacy, @stays_open)

      assert [%{"id" => 1, "result" => %{"contents" => [%{"text" => "now"}]}}] =
               socket |> response() |> answers()
    end

    test "drops a second answer, and waits for the other requests of the batch",
         %{socket: socket} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:phantom, :dispatch, :stop]])
      on_exit(fn -> :telemetry.detach(ref) end)
      post(socket, [{1, "alice"}, {"1", "bob"}], @batching, @stays_open)
      assert_receive {:started, "alice", _worker, alice}, @wait
      assert_receive {:started, "bob", _worker, bob}, @wait

      answer(:respond, alice.pid, 1, "first")
      answer(:respond, alice.pid, 1, "second")
      answer(:respond_error, alice.pid, 1, "third")
      answer(:respond, bob.pid, "1", "bob's")

      assert [
               %{"id" => 1, "result" => %{"content" => [%{"text" => "first"}]}},
               %{"id" => "1", "result" => %{"content" => [%{"text" => "bob's"}]}}
             ] = socket |> response() |> answers()

      session_id = alice.id
      stop = [:phantom, :dispatch, :stop]
      assert_received {^stop, ^ref, _, %{session_id: ^session_id, request_id: 1}}
      assert_received {^stop, ^ref, _, %{session_id: ^session_id, request_id: "1"}}
      refute_received {^stop, ^ref, _, %{session_id: ^session_id}}
    end

    test "drops the answer to a cancelled request of a batch", %{socket: socket} do
      post(socket, [{1, "alice"}, {2, "bob"}], @batching, @stays_open)
      assert_receive {:started, "alice", worker, alice}, @wait
      assert_receive {:started, "bob", _worker, bob}, @wait
      monitor = Process.monitor(worker)
      cancel(socket, alice)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :shutdown}, @wait

      answer(:respond, alice.pid, 1, "late")
      answer(:respond, bob.pid, 2, "bob's")

      assert [%{"id" => 2}] = socket |> response() |> answers()
    end
  end

  describe "Phantom.Router.call_tool/4" do
    test "leaves nothing for its caller when a tool answers after the timeout" do
      session = Session.new(nil, router: Router, assigns: %{observer: self()})

      assert {:error, :timeout} =
               Phantom.Router.call_tool(session, :report, %{user: "alice"}, timeout: 0)

      assert_receive {:started, "alice", worker, alice}, @wait
      monitor = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

      Enum.each([:respond, :respond_error, :progress, :notify, :finish], &late(&1, alice))

      assert {:messages, []} = Process.info(self(), :messages)
    end
  end

  defp connect(%{server: server} = context) do
    plug = {Phantom.LateResponseTest.Plug, observer: self()}
    port = listen(server, plug, context.test)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], @wait)
    on_exit(fn -> :gen_tcp.close(socket) end)
    {:ok, socket: socket}
  end

  defp listen(Bandit, plug, _name) do
    server =
      start_supervised!({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp listen(Plug.Cowboy, plug, name) do
    options = [ref: name, ip: {127, 0, 0, 1}, port: 0]
    start_supervised!({Plug.Cowboy, scheme: :http, plug: plug, options: options})
    :ranch.get_port(name)
  end

  # Alice's request ends by its timeout, with her tool yet to answer.
  defp timed_out_request(socket, version) do
    post(socket, "alice", version, @ends_soon)
    assert_receive {:connected, serving, connect_pid}, @wait
    assert_receive {:started, "alice", worker, session}, @wait
    send(worker, :answer_later)
    response = response(socket)
    refute response =~ "report of"

    %{session: session, serving: serving, connect_pid: connect_pid, response: response}
  end

  # The response to a request that is open while `before_answer` runs.
  defp answered_after(socket, version, before_answer, user \\ "bob") do
    post(socket, user, version, @stays_open)
    assert_receive {:started, ^user, worker, _session}, @wait
    before_answer.()
    send(worker, :answer)
    response(socket)
  end

  # The messages of an event stream's response.
  defp answers(response) do
    for "data: {" <> json <- String.split(response, ["\r\n", "\n"]), do: JSON.decode!("{" <> json)
  end

  defp answer(:respond, pid, id, text), do: Session.respond(pid, id, Phantom.Tool.text(text))

  defp answer(:respond_error, pid, id, text),
    do: Session.respond_error(pid, id, %{code: -32_000, message: text})

  defp late(:respond, %Session{} = session), do: late(:respond, session.pid)

  defp late(:respond, pid) when is_pid(pid),
    do: Session.respond(pid, 1, Phantom.Tool.text("PRIVATE REPORT OF alice"))

  defp late(:respond_error, session),
    do: Session.respond_error(session.pid, 1, %{code: -32_000, message: "alice failed"})

  defp late(:progress, session),
    do: Session.notify_progress(session.pid, "token", 1, 2, "alice is halfway")

  defp late(:notify, session) do
    Session.notify(session.pid, %{jsonrpc: "2.0", method: "notifications/alice", params: %{}})
  end

  defp late(:log, session), do: Phantom.ClientLogger.log(session, :error, "alice failed", "app")
  defp late(:finish, session), do: Session.finish(session)

  # One request of `user`, or a batch of `{id, user}`.
  defp post(socket, users, version, timeout) do
    meta =
      if version == @modern do
        %{
          "io.modelcontextprotocol/protocolVersion" => version,
          "io.modelcontextprotocol/clientCapabilities" => %{},
          "io.modelcontextprotocol/logLevel" => "debug",
          "progressToken" => "token"
        }
      else
        %{"protocolVersion" => version}
      end

    request = fn {id, user} ->
      %{
        jsonrpc: "2.0",
        id: id,
        method: "tools/call",
        params: %{name: "report", arguments: %{user: user}, _meta: meta}
      }
    end

    messages = if is_list(users), do: Enum.map(users, request), else: request.({1, users})
    post_body(socket, messages, version, timeout)
  end

  defp post(socket, method, params, version, timeout),
    do:
      post_body(
        socket,
        %{jsonrpc: "2.0", id: 1, method: method, params: params},
        version,
        timeout
      )

  defp post_body(socket, messages, version, timeout) do
    body = JSON.encode!(messages)

    assert :ok =
             :gen_tcp.send(socket, [
               "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n",
               "Accept: application/json, text/event-stream\r\nMCP-Protocol-Version: ",
               version,
               "\r\nMCP-Method: tools/call\r\nMCP-Name: report\r\nX-Session-Timeout: ",
               Integer.to_string(timeout),
               "\r\nContent-Length: ",
               Integer.to_string(byte_size(body)),
               "\r\n\r\n",
               body
             ])
  end

  # The client cancels on another connection, as its request has this one.
  defp cancel(socket, session) do
    {:ok, {ip, port}} = :inet.peername(socket)
    {:ok, other} = :gen_tcp.connect(ip, port, [:binary, active: false], @wait)

    body =
      JSON.encode!(%{
        jsonrpc: "2.0",
        method: "notifications/cancelled",
        params: %{requestId: session.request.id}
      })

    :ok =
      :gen_tcp.send(other, [
        "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n",
        "Accept: application/json, text/event-stream\r\nMCP-Protocol-Version: ",
        @legacy,
        "\r\nMCP-Session-Id: ",
        session.id,
        "\r\nX-Session-Timeout: ",
        Integer.to_string(@stays_open),
        "\r\nContent-Length: ",
        Integer.to_string(byte_size(body)),
        "\r\n\r\n",
        body
      ])

    assert {:ok, "HTTP/1.1 202" <> _} = :gen_tcp.recv(other, 0, @wait)
    :gen_tcp.close(other)
  end

  defp response(socket, acc \\ "") do
    if String.ends_with?(acc, "0\r\n\r\n") do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, @wait)
      response(socket, acc <> data)
    end
  end
end
