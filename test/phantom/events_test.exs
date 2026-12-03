defmodule Phantom.EventsTest.Router do
  use Phantom.Router,
    name: "Events test",
    events: [buffer_size: 5, min_heartbeat_ms: 10]

  def connect(session, %Plug.Conn{} = conn) do
    case Plug.Conn.get_req_header(conn, "x-principal") do
      [principal] -> {:ok, Phantom.Session.put_principal(session, principal)}
      [] -> {:ok, session}
    end
  end

  def connect(session, _context), do: {:ok, session}

  @description "An incident was opened"
  event "incident.created",
    emit_only: true,
    match: :match_incident,
    delivery: [:poll, :push, :webhook],
    payload_schema: %{type: "object", properties: %{severity: %{type: "string"}}} do
    field :severity, :string, in: ~w[P1 P2]
  end

  def match_incident(%{"severity" => severity}, occurrence, _session),
    do: occurrence.data.severity == severity

  def match_incident(_args, _occurrence, _session), do: true

  @description "A ticket changed"
  event "ticket.updated", poll_interval: 20 do
    field :queue, :string, required: true
  end

  # Tickets are `{position, queue}`; the cursor is the last position seen.
  def ticket_updated(%{"queue" => queue}, cursor, _session) do
    tickets = :persistent_term.get({__MODULE__, :tickets}, [])
    head = length(tickets)

    case cursor do
      nil ->
        {:ok, Phantom.Event.batch([], cursor: "#{head}")}

      "fail" ->
        {:error, Phantom.Request.internal_error("upstream down")}

      cursor ->
        position = String.to_integer(cursor)

        events =
          for {at, ^queue} <- Enum.with_index(tickets, 1) |> Enum.map(fn {q, i} -> {i, q} end),
              at > position do
            [event_id: "t#{at}", data: %{position: at}, cursor: "#{at}"]
          end

        {:ok, Phantom.Event.batch(events, cursor: "#{head}")}
    end
  end

  event("alert.raised", emit_only: true, delivery: [:push])

  def authorize_event_subscription(_name, %{"queue" => "secret"}, _session),
    do: {:error, "No access to this queue"}

  def authorize_event_subscription(_name, %{"severity" => "P2"}, _session) do
    if :persistent_term.get({__MODULE__, :revoked}, false), do: {:error, "Revoked"}, else: :ok
  end

  def authorize_event_subscription(_name, _args, _session), do: :ok
end

defmodule Phantom.EventsTest do
  use ExUnit.Case

  import Phantom.TestDispatcher
  import Plug.Conn

  alias Phantom.Event
  alias Phantom.EventsTest.Router
  alias Phantom.Test, as: PT

  @version "2026-07-28"
  @sub_id "io.modelcontextprotocol/subscriptionId"

  setup do
    start_supervised({Phoenix.PubSub, name: Test.PubSub})
    start_supervised({Phantom.Tracker, [name: Phantom.Tracker, pubsub_server: Test.PubSub]})
    PT.start(router: Router)

    on_exit(fn ->
      :persistent_term.erase({Router, :tickets})
      :persistent_term.erase({Router, :revoked})
    end)

    %{session: PT.build_session(Router, protocol_version: @version)}
  end

  defp put_tickets(queues), do: :persistent_term.put({Router, :tickets}, queues)

  describe "event macro" do
    test "builds event types with their schemas and handlers" do
      events = Router.__phantom__(:info).events |> Map.new(&{&1.name, &1})

      assert %Event{emit_only: true, handler: Router, function: nil, match: :match_incident} =
               events["incident.created"]

      assert %Event{function: :ticket_updated, delivery: [:poll, :push], poll_interval: 20} =
               events["ticket.updated"]

      assert events["incident.created"].description == "An incident was opened"
    end

    test "a runtime event type must have its handler function" do
      assert_raise RuntimeError, ~r/missing_handler\/3/, fn ->
        Phantom.Cache.add_event(Router, name: "missing.handler", handler: Router)
      end
    end
  end

  describe "events/list" do
    test "lists event types, leaving webhook out without a principal", %{session: session} do
      assert %{events: events} = PT.list_events(session)
      by_name = Map.new(events, &{&1.name, &1})

      assert by_name["incident.created"].delivery == ["poll", "push"]
      assert by_name["ticket.updated"].delivery == ["poll", "push"]
      assert by_name["alert.raised"].delivery == ["push"]

      assert by_name["incident.created"].inputSchema.properties.severity.enum == ~w[P1 P2]
      assert by_name["incident.created"].payloadSchema.type == "object"
      assert by_name["ticket.updated"].inputSchema.required == ["queue"]
    end

    test "offers webhook to a caller with a principal" do
      session = PT.build_session(Router, protocol_version: @version, principal: "user:1")
      %{events: events} = PT.list_events(session)
      assert Enum.find(events, &(&1.name == "incident.created")).delivery == ~w[poll push webhook]
    end

    test "is method not found on a legacy session" do
      session = PT.build_session(Router)
      assert {:jsonrpc_error, %{code: -32601}} = PT.list_events(session)
    end
  end

  describe "server/discover" do
    test "advertises the extension with listChanged" do
      session = PT.build_session(Router, protocol_version: @version, pubsub: Test.PubSub)

      request = %{PT.build_request("server/discover") | meta: session.request.meta}
      session = %{session | pid: self(), request: request}

      assert {:reply,
              %{capabilities: %{extensions: %{"io.modelcontextprotocol/events" => settings}}},
              _session} = Router.dispatch_method(["server/discover", %{}, request, session])

      assert settings == %{listChanged: true}
    end
  end

  describe "events/poll of an emit-only type" do
    test "a null cursor starts from now and returns no events", %{session: session} do
      :ok = Event.emit(Router, "incident.created", data: %{severity: "P1"})

      assert %{events: [], cursor: cursor, hasMore: false, truncated: false, nextPollMs: 30_000} =
               PT.poll_events(session, "incident.created")

      assert is_binary(cursor)
    end

    test "returns emitted events after the cursor that match the arguments", %{session: session} do
      %{cursor: cursor} = PT.poll_events(session, "incident.created", %{severity: "P1"})

      :ok = Event.emit(Router, "incident.created", event_id: "a", data: %{severity: "P1"})
      :ok = Event.emit(Router, "incident.created", event_id: "b", data: %{severity: "P2"})
      :ok = Event.emit(Router, "incident.created", event_id: "c", data: %{severity: "P1"})

      assert %{events: [a, c], cursor: next, hasMore: false} =
               PT.poll_events(session, "incident.created", %{severity: "P1"}, cursor: cursor)

      assert %{eventId: "a", name: "incident.created", data: %{severity: "P1"}} = a
      assert is_binary(a.timestamp)
      refute Map.has_key?(a, :cursor)
      assert c.eventId == "c"

      assert %{events: [], cursor: ^next} =
               PT.poll_events(session, "incident.created", %{severity: "P1"}, cursor: next)
    end

    test "maxEvents returns a partial batch with hasMore", %{session: session} do
      %{cursor: cursor} = PT.poll_events(session, "incident.created")
      for id <- ~w[a b c], do: Event.emit(Router, "incident.created", event_id: id, data: %{})

      assert %{events: [%{eventId: "a"}, %{eventId: "b"}], cursor: cursor, hasMore: true} =
               PT.poll_events(session, "incident.created", %{}, cursor: cursor, max_events: 2)

      assert %{events: [%{eventId: "c"}], hasMore: false} =
               PT.poll_events(session, "incident.created", %{}, cursor: cursor)
    end

    test "a cursor older than the buffer is truncated", %{session: session} do
      %{cursor: cursor} = PT.poll_events(session, "incident.created")
      for id <- 1..7, do: Event.emit(Router, "incident.created", event_id: "#{id}", data: %{})

      assert %{events: events, truncated: true} =
               PT.poll_events(session, "incident.created", %{}, cursor: cursor)

      assert Enum.map(events, & &1.eventId) == ~w[3 4 5 6 7]
    end

    test "maxAgeMs skips older events and marks the result truncated", %{session: session} do
      %{cursor: cursor} = PT.poll_events(session, "incident.created")
      Event.emit(Router, "incident.created", event_id: "old", data: %{})
      Process.sleep(20)

      assert %{events: [], truncated: true} =
               PT.poll_events(session, "incident.created", %{}, cursor: cursor, max_age_ms: 5)
    end

    test "an unreadable cursor restarts from now, truncated", %{session: session} do
      assert %{events: [], truncated: true} =
               PT.poll_events(session, "incident.created", %{}, cursor: "garbage")
    end
  end

  describe "events/poll of a type with a handler" do
    test "reads events from the handler", %{session: session} do
      put_tickets(~w[support])

      assert %{events: [], cursor: "1"} =
               PT.poll_events(session, "ticket.updated", %{queue: "support"})

      put_tickets(~w[support billing support])

      assert %{events: [%{eventId: "t3", data: %{position: 3}}], cursor: "3", nextPollMs: 20} =
               PT.poll_events(session, "ticket.updated", %{queue: "support"}, cursor: "1")
    end

    test "maxEvents splits a batch at an event's cursor", %{session: session} do
      put_tickets(~w[support support support])

      assert %{events: [%{eventId: "t1"}, %{eventId: "t2"}], cursor: "2", hasMore: true} =
               PT.poll_events(session, "ticket.updated", %{queue: "support"},
                 cursor: "0",
                 max_events: 2
               )
    end

    test "returns the handler's error", %{session: session} do
      assert {:jsonrpc_error, %{code: -32603, message: "upstream down"}} =
               PT.poll_events(session, "ticket.updated", %{queue: "support"}, cursor: "fail")
    end
  end

  describe "errors" do
    test "an unknown event type is NotFound", %{session: session} do
      assert {:jsonrpc_error, %{code: -32023, data: %{kind: "event"}}} =
               PT.poll_events(session, "nope")
    end

    test "a delivery mode the type doesn't offer is Unsupported", %{session: session} do
      assert {:jsonrpc_error, %{code: -32026, data: %{feature: "deliveryMode", value: "poll"}}} =
               PT.poll_events(session, "alert.raised")
    end

    test "arguments that don't match the input schema are InvalidParams", %{session: session} do
      assert {:jsonrpc_error, %{code: -32602, data: %{validation_errors: [_ | _]}}} =
               PT.poll_events(session, "ticket.updated", %{})

      assert {:jsonrpc_error, %{code: -32602}} =
               PT.poll_events(session, "incident.created", %{severity: "P9"})
    end

    test "a refused subscription is Forbidden", %{session: session} do
      assert {:jsonrpc_error, %{code: -32024, data: %{reason: "No access to this queue"}}} =
               PT.poll_events(session, "ticket.updated", %{queue: "secret"})
    end
  end

  describe "runtime event types" do
    test "add_event and remove_event change the list", %{session: session} do
      :ok =
        Phantom.Cache.add_event(Router,
          name: "build.finished",
          handler: Router,
          emit_only: true
        )

      %{events: events} = PT.list_events(session)
      assert Enum.any?(events, &(&1.name == "build.finished"))

      :ok = Phantom.Cache.remove_event(Router, "build.finished")
      %{events: events} = PT.list_events(session)
      refute Enum.any?(events, &(&1.name == "build.finished"))

      assert {:jsonrpc_error, %{code: -32023}} = PT.poll_events(session, "build.finished")
    end
  end

  describe "events/stream over HTTP" do
    test "confirms, then delivers emitted events, heartbeats, and ends on removal" do
      stream("incident.created", %{"severity" => "P1"}, heartbeat_ms: 30)

      assert_notify(%{
        method: "notifications/events/active",
        params: %{cursor: cursor, truncated: false, heartbeatMs: 30, _meta: %{@sub_id => "s1"}}
      })

      assert is_binary(cursor)
      wait_for_stream("incident.created")

      Event.emit(Router, "incident.created", event_id: "x", data: %{severity: "P2"})
      Event.emit(Router, "incident.created", event_id: "y", data: %{severity: "P1"})

      assert_notify(%{
        method: "notifications/events/event",
        params: %{
          eventId: "y",
          name: "incident.created",
          cursor: event_cursor,
          _meta: %{@sub_id => "s1"}
        }
      })

      assert is_binary(event_cursor)

      assert_notify(%{
        method: "notifications/events/heartbeat",
        params: %{cursor: ^event_cursor, _meta: %{@sub_id => "s1"}}
      })

      Event.terminate(Router, "incident.created")

      assert_notify(%{
        method: "notifications/events/terminated",
        params: %{error: %{code: -32023, data: %{kind: "event"}}, _meta: %{@sub_id => "s1"}}
      })

      assert_receive {:response, "s1", "message", %{result: %{_meta: %{@sub_id => "s1"}}}}
      assert_receive {:conn, _conn}, 1_000
    end

    test "replays from a cursor before delivering live events" do
      %{cursor: cursor} =
        PT.poll_events(PT.build_session(Router, protocol_version: @version), "incident.created")

      Event.emit(Router, "incident.created", event_id: "early", data: %{severity: "P1"})
      stream("incident.created", %{}, cursor: cursor)

      assert_notify(%{method: "notifications/events/active", params: %{cursor: ^cursor}})
      assert_notify(%{method: "notifications/events/event", params: %{eventId: "early"}})
    end

    test "polls a handler on its interval" do
      put_tickets([])
      stream("ticket.updated", %{"queue" => "support"})
      assert_notify(%{method: "notifications/events/active", params: %{cursor: "0"}})

      put_tickets(~w[support])

      assert_notify(%{
        method: "notifications/events/event",
        params: %{eventId: "t1", cursor: "1"}
      })
    end

    test "terminates with Forbidden when access is revoked" do
      stream("incident.created", %{"severity" => "P2"})
      assert_notify(%{method: "notifications/events/active"})
      wait_for_stream("incident.created")

      :persistent_term.put({Router, :revoked}, true)
      Event.emit(Router, "incident.created", data: %{severity: "P2"})

      assert_notify(%{
        method: "notifications/events/terminated",
        params: %{error: %{code: -32024, data: %{reason: "Revoked"}}}
      })
    end

    test "an invalid subscription is answered at once, with no stream" do
      stream("ticket.updated", %{"queue" => "secret"})
      assert_receive {:conn, conn}
      assert %{"error" => %{"code" => -32024}} = conn.resp_body |> sse_messages() |> hd()
    end

    test "requires Mcp-Name" do
      post(stream_body("incident.created", %{}, []), "events/stream")
      assert_receive {:conn, conn}
      assert conn.status == 400
      assert JSON.decode!(conn.resp_body)["error"]["code"] == -32020
    end

    test "stops when the response process exits" do
      stream_pid = stream("alert.raised", %{})
      assert_notify(%{method: "notifications/events/active"})
      [stream] = wait_for_stream("alert.raised")
      ref = Process.monitor(stream)

      Process.unlink(stream_pid)
      Process.exit(stream_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}
    end
  end

  describe "subscriptions/listen with eventsListChanged" do
    test "notifies when event types change" do
      listen_body = %{
        "jsonrpc" => "2.0",
        "id" => "listen",
        "method" => "subscriptions/listen",
        "params" => %{
          "notifications" => %{"eventsListChanged" => true},
          "_meta" => meta()
        }
      }

      post(listen_body, "subscriptions/listen")

      assert_notify(%{
        method: "notifications/subscriptions/acknowledged",
        params: %{notifications: %{"eventsListChanged" => true}}
      })

      wait_until(fn -> Phantom.Tracker.list_sessions() != [] end)
      Phantom.Cache.add_event(Router, name: "deploy.done", handler: Router, emit_only: true)

      assert_notify(%{
        method: "notifications/events/list_changed",
        params: %{_meta: %{@sub_id => "listen"}}
      })

      Phantom.Cache.remove_event(Router, "deploy.done")
    end
  end

  defp meta do
    %{
      "io.modelcontextprotocol/protocolVersion" => @version,
      "io.modelcontextprotocol/clientCapabilities" => %{}
    }
  end

  defp stream_body(name, args, opts) do
    params =
      %{"name" => name, "arguments" => args, "_meta" => meta()}
      |> Map.merge(
        Phantom.Utils.remove_nils(%{
          "cursor" => opts[:cursor],
          "heartbeatMs" => opts[:heartbeat_ms]
        })
      )

    %{"jsonrpc" => "2.0", "id" => "s1", "method" => "events/stream", "params" => params}
  end

  defp stream(name, args, opts \\ []),
    do: post(stream_body(name, args, opts), "events/stream", name)

  defp post(body, method, name \\ nil) do
    conn =
      :post
      |> Plug.Test.conn("/mcp", JSON.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", @version)
      |> put_req_header("mcp-method", method)

    conn = if name, do: put_req_header(conn, "mcp-name", name), else: conn
    call(conn, router: Router)
  end

  defp wait_for_stream(name) do
    wait_until(fn -> Registry.lookup(Phantom.Event.Registry, {Router, name}) != [] end)
    Registry.lookup(Phantom.Event.Registry, {Router, name}) |> Enum.map(&elem(&1, 0))
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end

  defp sse_messages(body) do
    body
    |> String.split("\n")
    |> Enum.flat_map(fn
      "data: " <> json -> [JSON.decode!(json)]
      _ -> []
    end)
  end
end
