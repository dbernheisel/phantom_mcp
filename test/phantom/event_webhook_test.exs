defmodule Phantom.EventWebhookTest.Router do
  use Phantom.Router,
    name: "Webhook test",
    events: [
      allow_private_webhook_urls: true,
      buffer_size: 3,
      webhook_min_ttl_ms: 200,
      webhook_retry_backoff: [50, 50],
      webhook_suspension: [min_attempts: 10, failure_rate: 0.5],
      webhook_verifications_per_minute: 1_000
    ]

  event "incident.created",
    emit_only: true,
    match: :match_incident,
    delivery: [:poll, :webhook] do
    field :severity, :string
  end

  def match_incident(%{"severity" => severity}, occurrence, _session),
    do: occurrence.data.severity == severity

  def match_incident(_args, _occurrence, _session), do: true

  def authorize_event_subscription(_name, _args, _session) do
    if :persistent_term.get({__MODULE__, :revoked}, false), do: {:error, "Revoked"}, else: :ok
  end
end

defmodule Phantom.EventWebhookTest.StrictRouter do
  use Phantom.Router, name: "Strict webhook test"

  event("incident.created", emit_only: true, delivery: [:webhook])
end

defmodule Phantom.EventWebhookTest.LimitedRouter do
  use Phantom.Router,
    name: "Limited webhook test",
    events: [allow_private_webhook_urls: true, webhook_verifications_per_minute: 1]

  event("incident.created", emit_only: true, delivery: [:webhook])
end

defmodule Phantom.EventWebhookTest.DurableRouter do
  use Phantom.Router,
    name: "Durable webhook test",
    events: [
      allow_private_webhook_urls: true,
      webhook_store: Phantom.Event.Webhook.DETSStore
    ]

  event("incident.created", emit_only: true, delivery: [:webhook])
end

defmodule Phantom.EventWebhookTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Phantom.Event
  alias Phantom.Event.Webhook
  alias Phantom.Event.Webhook.Delivery
  alias Phantom.Event.Webhook.DETSStore
  alias Phantom.EventWebhookTest.DurableRouter
  alias Phantom.EventWebhookTest.LimitedRouter
  alias Phantom.EventWebhookTest.Router
  alias Phantom.EventWebhookTest.StrictRouter
  alias Phantom.Test, as: PT

  @version "2026-07-28"
  @node System.find_executable("node")
  @verifier Path.expand("../support/verify_webhook.js", __DIR__)

  setup do
    start_supervised({Phoenix.PubSub, name: Test.PubSub})

    on_exit(fn ->
      :persistent_term.erase({Router, :revoked})
      :ets.delete_all_objects(Phantom.Event.Webhook.Verified)
      :ets.delete_all_objects(Phantom.Event.Webhook.ETSStore)

      stop_deliveries()
    end)

    {url, responder} = start_receiver()

    %{
      url: url,
      responder: responder,
      secret: secret(),
      session: session(Router, "user:1")
    }
  end

  defp session(router, principal),
    do: PT.build_session(router, protocol_version: @version, principal: principal)

  defp secret(bytes \\ 32), do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(bytes))

  # An endpoint that answers verification challenges and accepts everything
  # else, unless the test changes its answers.
  defp start_receiver do
    # Supervised before Bandit, so it stops after Bandit.
    responder = start_supervised!({Agent, fn -> &accept/1 end})
    test = self()

    plug = fn conn, _opts ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      message = JSON.decode!(body)
      send(test, {:webhook, message, Map.new(conn.req_headers), body})
      {status, answer} = Agent.get(responder, & &1).(message)
      Plug.Conn.send_resp(conn, status, answer)
    end

    {:ok, pid} =
      start_supervised({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    {"http://127.0.0.1:#{port}/hooks", responder}
  end

  defp accept(%{"type" => "verification", "challenge" => challenge}),
    do: {200, JSON.encode!(%{challenge: challenge})}

  defp accept(_message), do: {204, ""}

  defp respond(responder, fun), do: Agent.update(responder, fn _ -> fun end)

  defp subscribe(context, args \\ %{}, opts \\ []) do
    opts = Keyword.merge([url: context.url, secret: context.secret], opts)
    PT.subscribe_events(opts[:session] || context.session, "incident.created", args, opts)
  end

  # Checks the signature with the Standard Webhooks npm package, when node is
  # installed, and with a separate computation here.
  defp assert_signed(headers, body, secret) do
    %{"webhook-id" => id, "webhook-timestamp" => timestamp, "webhook-signature" => signatures} =
      headers

    "whsec_" <> key = secret
    mac = :crypto.mac(:hmac, :sha256, Base.decode64!(key), "#{id}.#{timestamp}.#{body}")
    assert ("v1," <> Base.encode64(mac)) in String.split(signatures, " ")

    if @node do
      headers = Map.take(headers, ~w[webhook-id webhook-timestamp webhook-signature])

      assert {"verified", 0} =
               System.cmd("node", [@verifier, secret, JSON.encode!(headers), Base.encode64(body)],
                 stderr_to_stdout: true
               )
    end
  end

  defp wait_for_down(id) do
    pid = Delivery.whereis(id)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
  end

  defp stop_deliveries do
    for {_, pid, _, [Delivery]} <- DynamicSupervisor.which_children(Phantom.Event.Supervisor),
        is_pid(pid),
        do: DynamicSupervisor.terminate_child(Phantom.Event.Supervisor, pid)
  end

  # Unsupervised, so it outlives the test until the deliveries that write to
  # it are stopped.
  defp start_dets_store(path) do
    {:ok, pid} = DETSStore.start_link(path: path)
    Process.unlink(pid)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # What a node killed during a write leaves: the third word of a DETS file
  # says whether it was closed.
  defp mark_not_closed(path) do
    {:ok, file} = :file.open(path, [:read, :write, :raw, :binary])
    :ok = :file.pwrite(file, 8, <<0::32>>)
    :ok = :file.close(file)
  end

  defp eventually(fun) do
    Enum.find_value(1..100, fn _attempt -> fun.() || (Process.sleep(10) && nil) end) ||
      flunk("timed out")
  end

  describe "events/subscribe" do
    test "verifies the endpoint, then answers with the subscription", context do
      assert %{
               id: "sub_" <> _ = id,
               refreshBefore: refresh_before,
               cursor: cursor,
               truncated: false
             } =
               result = subscribe(context, %{severity: "P1"})

      refute Map.has_key?(result, :deliveryStatus)
      assert is_binary(cursor)
      assert {:ok, _at, 0} = DateTime.from_iso8601(refresh_before)

      assert_receive {:webhook, %{"type" => "verification", "challenge" => challenge}, headers,
                      body}

      assert is_binary(challenge)
      assert headers["x-mcp-subscription-id"] == id
      assert headers["content-type"] == "application/json"
      assert headers["webhook-id"] =~ ~r/^msg_verification_[A-Za-z0-9_-]+$/
      assert_signed(headers, body, context.secret)
    end

    test "is idempotent for the same principal, URL, name, and arguments", context do
      %{id: id} = subscribe(context, %{severity: "P1"})

      assert %{id: ^id, deliveryStatus: %{active: true, lastError: nil}} =
               subscribe(context, %{severity: "P1"})

      assert %{id: other} = subscribe(context, %{severity: "P2"})
      assert other != id

      assert %{id: another} = subscribe(%{context | session: session(Router, "user:2")})
      assert another != id
    end

    test "the id doesn't depend on the order of the arguments' keys" do
      assert Webhook.derive_id(Router, "p", "https://x.test", "e", %{
               "a" => 1,
               "b" => %{"c" => 2, "d" => 3}
             }) ==
               Webhook.derive_id(Router, "p", "https://x.test", "e", %{
                 "b" => %{"d" => 3, "c" => 2},
                 "a" => 1
               })
    end

    test "verifies a principal's URL once", context do
      subscribe(context, %{severity: "P1"})
      assert_receive {:webhook, %{"type" => "verification"}, _headers, _body}

      subscribe(context, %{severity: "P2"})
      refute_receive {:webhook, %{"type" => "verification"}, _headers, _body}, 100

      subscribe(%{context | session: session(Router, "user:2")})
      assert_receive {:webhook, %{"type" => "verification"}, _headers, _body}
    end

    test "an endpoint that doesn't echo the challenge fails verification", context do
      respond(context.responder, fn _message -> {200, ~s({"challenge":"nope"})} end)

      assert {:jsonrpc_error, %{code: -32027, data: %{reason: "challenge_failed"}}} =
               subscribe(context)

      refute Delivery.whereis(
               Webhook.derive_id(Router, "user:1", context.url, "incident.created", %{})
             )
    end

    test "an endpoint that fails or can't be reached fails verification", context do
      respond(context.responder, fn _message -> {503, ""} end)
      assert {:jsonrpc_error, %{code: -32027, data: %{reason: "http_5xx"}}} = subscribe(context)

      {:ok, socket} = :gen_tcp.listen(0, ip: :loopback)
      {:ok, port} = :inet.port(socket)
      :gen_tcp.close(socket)

      assert {:jsonrpc_error, %{code: -32027, data: %{reason: "connection_refused"}}} =
               subscribe(context, %{}, url: "http://127.0.0.1:#{port}/hooks")
    end

    test "limits verifications per host", context do
      session = session(LimitedRouter, "user:1")
      assert %{id: _} = subscribe(context, %{}, session: session)

      assert {:jsonrpc_error, %{code: -32025}} =
               subscribe(context, %{}, session: session(LimitedRouter, "user:2"))
    end

    test "requires a principal", context do
      session = PT.build_session(Router, protocol_version: @version)

      assert {:jsonrpc_error, %{code: -32024}} = subscribe(context, %{}, session: session)

      assert {:jsonrpc_error, %{code: -32024}} =
               PT.unsubscribe_events(session, "incident.created", %{}, url: context.url)
    end

    test "requires a Standard Webhooks secret", context do
      for secret <- ["whsec_" <> Base.encode64("short"), secret(65), "secret", "whsec_!!"] do
        assert {:jsonrpc_error, %{code: -32602, data: %{delivery: %{secret: _}}}} =
                 subscribe(context, %{}, secret: secret)
      end
    end

    test "requires https and a public address" do
      session = session(StrictRouter, "user:1")

      for url <- ["http://93.184.216.34/hooks", "https://127.0.0.1/hooks"] do
        assert {:jsonrpc_error, %{code: -32602, data: %{delivery: %{url: _}}}} =
                 PT.subscribe_events(session, "incident.created", %{}, url: url, secret: secret())
      end
    end

    test "grants a TTL within the router's bounds", context do
      %{refreshBefore: at} = subscribe(context, %{}, ttl_ms: 1)
      {:ok, at, 0} = DateTime.from_iso8601(at)
      assert DateTime.diff(at, DateTime.utc_now(), :millisecond) in 0..200

      # No expiry needs a durable store.
      %{refreshBefore: at} = subscribe(context, %{severity: "P1"}, ttl_ms: nil)
      {:ok, at, 0} = DateTime.from_iso8601(at)
      assert_in_delta DateTime.diff(at, DateTime.utc_now(), :hour), 24, 1

      assert {:jsonrpc_error, %{code: -32602}} = subscribe(context, %{}, ttl_ms: "soon")
    end

    test "ends a subscription that isn't refreshed", context do
      %{id: id} = subscribe(context, %{}, ttl_ms: 1)
      wait_for_down(id)
      refute Enum.any?(Webhook.ETSStore.list(Router), &(&1.id == id))
    end
  end

  describe "delivery" do
    test "POSTs matching events, signed, with the watermark cursor", context do
      %{id: id, cursor: cursor} = subscribe(context, %{severity: "P1"})
      assert_receive {:webhook, %{"type" => "verification"}, _headers, _body}

      # The watermark in b's body is before b, until b is acknowledged.
      Event.emit(Router, "incident.created", event_id: "b", data: %{severity: "P1"})
      Event.emit(Router, "incident.created", event_id: "a", data: %{severity: "P2"})

      assert_receive {:webhook, %{"eventId" => "b"} = message, headers, body}

      assert %{"name" => "incident.created", "data" => %{"severity" => "P1"}, "cursor" => ^cursor} =
               message

      assert headers["x-mcp-subscription-id"] == id
      assert headers["webhook-id"] =~ ~r/^msg_[A-Za-z0-9_-]+$/
      assert_signed(headers, body, context.secret)
      refute_receive {:webhook, %{"eventId" => "a"}, _headers, _body}, 50

      # Once acknowledged, the refresh carries the cursor past it.
      %{cursor: next, deliveryStatus: %{lastDeliveryAt: at}} =
        subscribe(context, %{severity: "P1"})

      assert next != cursor
      assert is_binary(at)
    end

    test "retries each event with the same webhook-id, and holds the watermark", context do
      %{cursor: start} = subscribe(context)

      respond(context.responder, fn
        %{"eventId" => "a"} -> {500, ""}
        message -> accept(message)
      end)

      Event.emit(Router, "incident.created", event_id: "a", data: %{severity: "P1"})
      Event.emit(Router, "incident.created", event_id: "b", data: %{severity: "P1"})

      assert_receive {:webhook, %{"eventId" => "b", "cursor" => ^start}, _headers, _body}
      assert_receive {:webhook, %{"eventId" => "a"}, %{"webhook-id" => message_id}, _body}
      assert_receive {:webhook, %{"eventId" => "a"}, %{"webhook-id" => ^message_id}, _body}
      assert_receive {:webhook, %{"eventId" => "a"}, %{"webhook-id" => ^message_id}, _body}
      refute_receive {:webhook, %{"eventId" => "a"}, _headers, _body}, 150

      # Given up on, it no longer holds the watermark back.
      assert %{cursor: cursor, deliveryStatus: %{active: true, lastError: "http_5xx"}} =
               subscribe(context)

      assert cursor != start
    end

    test "doesn't retry 410 or 413", context do
      subscribe(context)
      assert_receive {:webhook, %{"type" => "verification"}, _headers, _body}
      respond(context.responder, fn _message -> {410, ""} end)
      Event.emit(Router, "incident.created", event_id: "gone", data: %{severity: "P1"})
      assert_receive {:webhook, %{"eventId" => "gone"}, _headers, _body}

      respond(context.responder, fn _message -> {413, ""} end)
      Event.emit(Router, "incident.created", event_id: "big", data: %{severity: "P1"})
      assert_receive {:webhook, %{"eventId" => "big"}, _headers, _body}

      refute_receive {:webhook, _message, _headers, _body}, 150
    end

    test "suspends after sustained failures, and resumes on refresh with a gap", context do
      subscribe(context)
      respond(context.responder, fn _message -> {500, ""} end)

      for id <- 1..4,
          do: Event.emit(Router, "incident.created", event_id: "#{id}", data: %{severity: "P1"})

      Process.sleep(300)

      # Missed while suspended: the buffer holds only the last 3.
      for id <- 5..8,
          do: Event.emit(Router, "incident.created", event_id: "#{id}", data: %{severity: "P1"})

      refute_receive {:webhook, %{"eventId" => "5"}, _headers, _body}, 100

      respond(context.responder, &accept/1)

      assert %{deliveryStatus: %{active: false, lastError: "http_5xx", failedSince: since}} =
               subscribe(context)

      assert is_binary(since)
      assert_receive {:webhook, %{"type" => "gap", "cursor" => cursor}, headers, body}
      assert is_binary(cursor)
      assert headers["webhook-id"] =~ ~r/^msg_gap_/
      assert_signed(headers, body, context.secret)

      for id <- ~w[6 7 8], do: assert_receive({:webhook, %{"eventId" => ^id}, _headers, _body})
      assert %{deliveryStatus: %{active: true}} = subscribe(context)
    end

    test "dual-signs with the old and new secrets after rotation", context do
      subscribe(context)
      new_secret = secret()
      subscribe(context, %{}, secret: new_secret)

      Event.emit(Router, "incident.created", event_id: "r", data: %{severity: "P1"})
      assert_receive {:webhook, %{"eventId" => "r"}, headers, body}

      assert length(String.split(headers["webhook-signature"], " ")) == 2
      assert_signed(headers, body, context.secret)
      assert_signed(headers, body, new_secret)
    end

    test "restarts after a crash with its latest secret and cursor", context do
      %{id: id, cursor: start} = subscribe(context)
      Event.emit(Router, "incident.created", event_id: "a", data: %{severity: "P1"})
      assert_receive {:webhook, %{"eventId" => "a"}, _headers, _body}

      # Refresh with a new secret, once "a" is acknowledged.
      new_secret = secret()
      eventually(fn -> subscribe(context, %{}, secret: new_secret).cursor != start end)

      pid = Delivery.whereis(id)
      Process.exit(pid, :kill)
      eventually(fn -> Delivery.whereis(id) not in [nil, pid] end)

      # Already running: starting it again does nothing.
      assert Delivery.start(Router, id) == :ignore

      Event.emit(Router, "incident.created", event_id: "b", data: %{severity: "P1"})
      assert_receive {:webhook, %{"eventId" => "b"}, headers, body}
      assert_signed(headers, body, new_secret)
      refute_receive {:webhook, %{"eventId" => "a"}, _headers, _body}, 100
    end

    test "POSTs terminated when access is revoked", context do
      %{id: id} = subscribe(context)
      :persistent_term.put({Router, :revoked}, true)
      Event.emit(Router, "incident.created", data: %{severity: "P1"})

      assert_receive {:webhook, %{"type" => "terminated", "error" => error}, headers, body}
      assert %{"code" => -32024, "data" => %{"reason" => "Revoked"}} = error
      assert headers["webhook-id"] =~ ~r/^msg_terminated_/
      assert_signed(headers, body, context.secret)
      refute Delivery.whereis(id)
    end

    test "POSTs terminated when the event type ends", context do
      subscribe(context)
      Event.terminate(Router, "incident.created")

      assert_receive {:webhook, %{"type" => "terminated", "error" => %{"code" => -32023}},
                      _headers, _body}
    end
  end

  describe "events/unsubscribe" do
    test "stops deliveries", context do
      %{id: id} = subscribe(context, %{severity: "P1"})

      assert %{} =
               PT.unsubscribe_events(context.session, "incident.created", %{severity: "P1"},
                 url: context.url
               )

      refute Delivery.whereis(id)
      Event.emit(Router, "incident.created", data: %{severity: "P1"})
      refute_receive {:webhook, %{"eventId" => _}, _headers, _body}, 100

      # Unsubscribing again is fine.
      assert %{} =
               PT.unsubscribe_events(context.session, "incident.created", %{severity: "P1"},
                 url: context.url
               )
    end
  end

  describe "the DETS store" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      path = Path.join([tmp_dir, "new", "webhooks.dets"])
      start_dets_store(path)

      on_exit(fn ->
        stop_deliveries()
        GenServer.stop(DETSStore)
      end)

      %{path: path}
    end

    test "grants no expiry, and restores subscriptions", context do
      session = session(DurableRouter, "user:1")

      assert %{id: id, refreshBefore: nil} =
               subscribe(context, %{}, session: session, ttl_ms: nil)

      assert [%Webhook{id: ^id, refresh_before: nil}] = DETSStore.list(DurableRouter)

      DynamicSupervisor.terminate_child(Phantom.Event.Supervisor, Delivery.whereis(id))
      refute Delivery.whereis(id)

      :ok = Webhook.restore(DurableRouter)
      assert Delivery.whereis(id)

      Event.emit(DurableRouter, "incident.created", event_id: "kept", data: %{})
      assert_receive {:webhook, %{"eventId" => "kept"}, %{"x-mcp-subscription-id" => ^id}, _body}
    end

    test "keeps subscriptions in its file across a restart", context do
      session = session(DurableRouter, "user:1")
      %{id: id} = subscribe(context, %{}, session: session, ttl_ms: nil)
      DynamicSupervisor.terminate_child(Phantom.Event.Supervisor, Delivery.whereis(id))

      GenServer.stop(DETSStore)
      start_dets_store(context.path)

      assert [%Webhook{id: ^id}] = DETSStore.list(DurableRouter)
      assert mode(context.path) == 0o600

      :ok = DETSStore.delete(DurableRouter, id)
      assert DETSStore.list(DurableRouter) == []
    end

    test "creates a folder only the application's user can enter", %{path: path} do
      assert mode(Path.dirname(path)) == 0o700

      GenServer.stop(DETSStore)
      refute capture_log(fn -> start_dets_store(path) end) =~ "open to other users"
    end

    test "creates a private folder for a path with dots in it", context do
      GenServer.stop(DETSStore)
      start_dets_store(Path.join(context.tmp_dir, "dots/missing/../webhooks.dets"))

      assert mode(Path.join(context.tmp_dir, "dots")) == 0o700
      assert mode(Path.join(context.tmp_dir, "dots/webhooks.dets")) == 0o600
    end

    @tag :capture_log
    test "repairs its file in that folder", %{path: path} do
      :ok = DETSStore.put(DurableRouter, %Webhook{id: "sub_kept"})
      GenServer.stop(DETSStore)
      mark_not_closed(path)
      %{inode: inode} = File.stat!(path)

      start_dets_store(path)

      # A repair replaces the file with its temporary one.
      assert File.stat!(path).inode != inode
      assert [%Webhook{id: "sub_kept"}] = DETSStore.list(DurableRouter)
      assert mode(Path.dirname(path)) == 0o700
      assert mode(path) == 0o600
    end

    @tag :capture_log
    test "names the folder it can't create", context do
      GenServer.stop(DETSStore)
      Process.flag(:trap_exit, true)

      # A file in the folder's place, and in its parent's.
      for folder <- [context.path, Path.join(context.path, "folder")] do
        assert {:error, {%File.Error{path: ^folder, reason: :enotdir}, _stacktrace}} =
                 DETSStore.start_link(path: Path.join(folder, "webhooks.dets"))
      end

      start_dets_store(context.path)
    end

    test "warns about a folder that others can enter, and keeps its mode", context do
      GenServer.stop(DETSStore)
      folder = Path.join(context.tmp_dir, "shared")
      File.mkdir!(folder)
      File.chmod!(folder, 0o755)
      path = Path.join(folder, "webhooks.dets")

      log = capture_log(fn -> start_dets_store(path) end)

      assert log =~ "#{folder} is open to other users (mode 755)"
      assert log =~ "webhooks.dets"
      assert mode(folder) == 0o755
      assert mode(path) == 0o600
    end
  end
end
