defmodule Phantom.Event.Stream do
  @moduledoc false
  # One `events/stream` subscription. It sends notifications through the
  # session process that owns the response stream (an SSE response, or stdout
  # on stdio), and ends when that process does, or when the client cancels.
  #
  # It fetches after its cursor when an emit wakes it, and, for a type with a
  # handler, every `poll_interval`. A heartbeat carries the cursor whenever
  # `heartbeatMs` passes without another message.
  #
  # ```mermaid
  # stateDiagram-v2
  #   [*] --> Active: notifications/events/active, replayed events
  #   Active --> Active: emit or poll tick / fetch, notifications/events/event
  #   Active --> Active: heartbeatMs idle / notifications/events/heartbeat
  #   Active --> Active: fetch failed / notifications/events/error
  #   Active --> [*]: access revoked or type removed / notifications/events/terminated
  #   Active --> [*]: session process exits, or notifications/cancelled
  # ```

  use GenServer, restart: :temporary

  alias Phantom.Event
  alias Phantom.Event.Buffer
  alias Phantom.Request
  alias Phantom.Session
  alias Phantom.Tool.JSONSchema

  require Logger

  @subscription_id "io.modelcontextprotocol/subscriptionId"

  def start(opts) do
    DynamicSupervisor.start_child(Phantom.Event.Supervisor, {__MODULE__, opts})
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, Map.new(opts))

  @doc """
  Cancel the session's stream for `request_id`, as stdio clients do with
  `notifications/cancelled`. HTTP clients close the response instead, and a
  cancellation sent on another request finds no stream here.
  """
  def cancel(%Session{pid: pid}, request_id) when is_pid(pid) do
    Registry.dispatch(Phantom.Event.Registry, {:stream, pid, request_id}, fn entries ->
      for {stream, _value} <- entries, do: send(stream, :cancel)
    end)
  end

  def cancel(_session, _request_id), do: :ok

  @impl GenServer
  def init(%{session: session, event: event, request_id: request_id} = state) do
    Process.monitor(session.pid)
    Buffer.subscribe(session.router, event.name)
    Registry.register(Phantom.Event.Registry, {:stream, session.pid, request_id}, nil)
    {:ok, Map.merge(state, %{heartbeat: nil, poll: nil}), {:continue, :activate}}
  end

  @impl GenServer
  def handle_continue(:activate, %{batch: batch} = state) do
    active_cursor = if batch.events == [], do: batch.cursor, else: state.cursor

    state
    |> notify("notifications/events/active", %{
      cursor: active_cursor,
      truncated: batch.truncated,
      heartbeatMs: state.heartbeat_ms
    })
    |> deliver(batch)
    |> schedule_poll()
    |> then(&{:noreply, &1})
  end

  @impl GenServer
  def handle_info({:phantom_event, _router, _name}, state), do: {:noreply, drain(state)}

  def handle_info(:poll, state), do: {:noreply, state |> drain() |> schedule_poll()}

  def handle_info(:heartbeat, state) do
    {:noreply, notify(state, "notifications/events/heartbeat", %{cursor: state.cursor})}
  end

  def handle_info({:phantom_event_terminate, _router, _name, error}, state),
    do: terminate_subscription(state, error)

  # The session forgets the request and stops this process. The spec says not
  # to answer a cancelled request.
  def handle_info(:cancel, state) do
    GenServer.cast(state.session.pid, {:cancel_request, state.request_id})
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def format_status(status) do
    update_in(status.state, fn %{event: event, args: args} = state ->
      %{state | args: JSONSchema.redact(event.input_schema, args)}
    end)
  end

  defp drain(state) do
    %{event: event, session: session} = state

    with :ok <-
           Phantom.Router.authorize_event_subscription(session.router, event, state.args, session),
         {:ok, batch} <- fetch(state) do
      deliver(state, batch)
    else
      {:forbidden, error} ->
        send(self(), {:phantom_event_terminate, session.router, event.name, error})
        state

      {:error, error} ->
        notify(state, "notifications/events/error", %{error: error})
    end
  end

  defp fetch(%{event: event, args: args, cursor: cursor, session: session}) do
    Event.fetch(event, args, cursor, session, [])
  rescue
    exception ->
      Logger.error(Exception.format(:error, exception, __STACKTRACE__))
      {:error, Request.internal_error("Failed to read events")}
  end

  defp deliver(state, batch) do
    state =
      if batch.truncated,
        do:
          notify(state, "notifications/events/active", %{
            cursor: batch.cursor,
            truncated: true,
            heartbeatMs: state.heartbeat_ms
          }),
        else: state

    last = length(batch.events) - 1

    state =
      batch.events
      |> Enum.with_index()
      |> Enum.reduce(state, fn {occurrence, index}, acc ->
        cursor = if index == last, do: batch.cursor, else: occurrence.cursor
        payload = Event.occurrence_json(acc.event.name, occurrence, cursor)
        notify(acc, "notifications/events/event", payload)
      end)

    if batch.has_more, do: send(self(), {:phantom_event, nil, nil})
    %{state | cursor: batch.cursor}
  end

  defp terminate_subscription(state, error) do
    state = notify(state, "notifications/events/terminated", %{error: error})

    Session.respond(state.session.pid, state.request_id, %{
      _meta: %{@subscription_id => state.request_id}
    })

    if state.finish, do: Session.finish(state.session.pid)
    {:stop, :normal, state}
  end

  defp notify(state, method, params) do
    params = Map.put(params, :_meta, %{@subscription_id => state.request_id})
    GenServer.cast(state.session.pid, {:send, %{jsonrpc: "2.0", method: method, params: params}})
    schedule_heartbeat(state)
  end

  defp schedule_heartbeat(state) do
    if state.heartbeat, do: Process.cancel_timer(state.heartbeat)
    %{state | heartbeat: Process.send_after(self(), :heartbeat, state.heartbeat_ms)}
  end

  defp schedule_poll(%{event: %Event{emit_only: true}} = state), do: state

  defp schedule_poll(state),
    do: %{state | poll: Process.send_after(self(), :poll, state.event.poll_interval)}
end
