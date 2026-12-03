defmodule Phantom.Event.Webhook.Delivery do
  @moduledoc false
  # Delivers one webhook subscription. It registers in Group by the
  # subscription's id, so there is one per subscription across the cluster,
  # and a refresh on any node finds it. It reads the subscription from the
  # store when it starts, so a restart after a crash carries on with the
  # latest secret, expiry, and cursor. Each change is saved to the store and
  # to the registration's metadata, which every node holds, so
  # `Phantom.Event.Webhook.Handoff` can start it on another node.
  #
  # Each event is POSTed in its own task and retried on its own. The cursor in
  # each body is the watermark: every event at or before it was acknowledged
  # or given up on, so the client can persist it whatever order deliveries
  # arrive in. `queue` holds the undelivered entries in order, and the
  # watermark advances past an entry once it and every entry before it are
  # done.
  #
  # ```mermaid
  # stateDiagram-v2
  #   [*] --> Active: events/subscribe, after verification
  #   Active --> Active: emit or poll tick / POST each event
  #   Active --> Active: events/subscribe / new TTL, secret
  #   Active --> Suspended: sustained failures
  #   Suspended --> Active: events/subscribe / retry pending events
  #   Suspended --> [*]: no expiry / POST terminated
  #   Active --> [*]: access revoked or type removed / POST terminated
  #   Active --> [*]: TTL expired, or events/unsubscribe
  # ```

  use GenServer, restart: :transient

  @compile {:no_warn_undefined, Group}

  alias Phantom.Event
  alias Phantom.Event.Buffer
  alias Phantom.Event.Webhook
  alias Phantom.Request
  alias Phantom.Session

  require Logger

  @rotation_grace to_timeout(minute: 5)
  @retry_backoff [
    to_timeout(second: 5),
    to_timeout(second: 30),
    to_timeout(minute: 2),
    to_timeout(minute: 10)
  ]
  @suspension [window_ms: to_timeout(hour: 1), min_attempts: 100, failure_rate: 0.95]

  @group Phantom.Group
  @prefix "phantom/webhook/"
  # In-flight POSTs time out after 5 seconds.
  @hand_off_wait to_timeout(second: 6)

  def start(router, id),
    do: DynamicSupervisor.start_child(Phantom.Event.Supervisor, {__MODULE__, {router, id}})

  def start_link({router, id}), do: GenServer.start_link(__MODULE__, {router, id})

  # Group removes a registration shortly after its process exits.
  def whereis(id) do
    case Group.lookup(@group, key(id)) do
      {pid, _meta} when node(pid) != node() -> pid
      {pid, _meta} -> if Process.alive?(pid), do: pid
      nil -> nil
    end
  end

  def refresh(pid, secret, refresh_before),
    do: GenServer.call(pid, {:refresh, secret, refresh_before})

  def unsubscribe(pid), do: GenServer.call(pid, :unsubscribe)

  # Finish in-flight POSTs, then exit for another node to take over.
  def hand_off(pid), do: GenServer.call(pid, :hand_off, @hand_off_wait + to_timeout(second: 1))

  # Every delivery's Group key starts with this.
  def prefix, do: @prefix

  defp key(id), do: @prefix <> id

  @impl GenServer
  def init({router, id}) do
    store = Webhook.store(router)

    with {:ok, subscription} <- store.fetch(router, id),
         :ok <- register(subscription) do
      Buffer.subscribe(router, subscription.name)
      {:ok, subscription |> new_state() |> schedule_expiry(), {:continue, :start}}
    else
      # Unsubscribed or ended since: nothing to deliver.
      :error ->
        :ignore

      # Delivered by another process. One on another node keeps its own copy.
      {:error, :taken} ->
        with {pid, _meta} when node(pid) != node() <- Group.lookup(@group, key(id)),
             do: store.delete(router, id)

        :ignore
    end
  end

  # A local process that just exited, such as the one this restarts, may not
  # be removed yet, or only just.
  defp register(subscription) do
    key = key(subscription.id)
    meta = %{subscription: subscription}

    with {:error, :taken} = taken <- Group.register(@group, key, meta) do
      case Group.lookup(@group, key) do
        nil ->
          Group.register(@group, key, meta)

        {pid, _meta} when node(pid) == node() ->
          if Process.alive?(pid) do
            taken
          else
            Group.unregister(@group, key)
            Group.register(@group, key, meta)
          end

        _remote ->
          taken
      end
    end
  end

  defp new_state(%{router: router} = subscription) do
    %{
      subscription: subscription,
      session:
        Session.new(nil,
          router: router,
          principal: subscription.principal,
          assigns: subscription.assigns
        ),
      previous_secret: nil,
      cursor: subscription.cursor,
      queue: :queue.new(),
      entries: %{},
      tasks: %{},
      seq: 0,
      active: true,
      paused: [],
      outcomes: [],
      last_delivery_at: nil,
      last_error: nil,
      failed_since: nil,
      expiry: nil,
      poll: nil,
      backoff: Webhook.option(router, :webhook_retry_backoff, @retry_backoff),
      suspension: Keyword.merge(@suspension, Webhook.option(router, :webhook_suspension, []))
    }
  end

  @impl GenServer
  def handle_continue(:start, state), do: {:noreply, state |> drain() |> schedule_poll()}

  @impl GenServer
  def handle_call({:refresh, secret, refresh_before}, _from, state) do
    %{subscription: subscription} = state

    previous =
      if secret == subscription.secret,
        do: state.previous_secret,
        else: {subscription.secret, now() + @rotation_grace}

    subscription = %{subscription | secret: secret, refresh_before: refresh_before}
    save(subscription)

    status = status(state)

    state =
      %{state | subscription: subscription, previous_secret: previous}
      |> schedule_expiry()
      |> reactivate()

    {:reply,
     {:ok,
      %{
        id: subscription.id,
        refreshBefore: Webhook.iso8601(refresh_before),
        cursor: subscription.cursor,
        truncated: false,
        deliveryStatus: status
      }}, state}
  end

  def handle_call(:unsubscribe, _from, state) do
    store(state.subscription).delete(state.subscription.router, state.subscription.id)
    {:stop, :normal, :ok, state}
  end

  # The node is stopping. Whatever is acknowledged by then moves the cursor
  # the next node starts from; the rest is sent again from there.
  def handle_call(:hand_off, _from, state) do
    case await_tasks(state, now() + @hand_off_wait) do
      {:noreply, %{subscription: subscription} = state} ->
        meta = %{subscription: subscription, handoff: true}
        :ok = Group.register(@group, key(subscription.id), meta)
        {:stop, {:shutdown, :handoff}, :ok, state}

      {:stop, reason, state} ->
        {:stop, reason, :ok, state}
    end
  end

  @impl GenServer
  def handle_info({:phantom_event, _router, _name}, state), do: {:noreply, drain(state)}
  def handle_info(:poll, state), do: {:noreply, state |> drain() |> schedule_poll()}

  def handle_info({:retry, seq}, %{active: true} = state), do: {:noreply, attempt(state, seq)}
  def handle_info({:retry, seq}, state), do: {:noreply, %{state | paused: [seq | state.paused]}}

  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {seq, tasks} = Map.pop(state.tasks, ref)
    handle_result(%{state | tasks: tasks}, seq, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.tasks, ref) do
    {seq, tasks} = Map.pop(state.tasks, ref)
    handle_result(%{state | tasks: tasks}, seq, {:error, reason})
  end

  def handle_info({:phantom_event_terminate, _router, _name, error}, state),
    do: end_subscription(state, error)

  def handle_info(:expire, state) do
    store(state.subscription).delete(state.subscription.router, state.subscription.id)
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  ## Reading events

  # Suspended subscriptions read nothing: on reactivation, a buffer that has
  # moved past the cursor sends a `gap` envelope.
  defp drain(%{active: false} = state), do: state

  defp drain(state) do
    %{subscription: subscription, session: session} = state

    with {:ok, event} <- fetch_type(subscription),
         :ok <-
           Phantom.Router.authorize_event_subscription(
             subscription.router,
             event,
             subscription.arguments,
             session
           ),
         {:ok, batch} <- fetch(event, state) do
      deliver(state, batch)
    else
      {:forbidden, error} ->
        send(self(), {:phantom_event_terminate, subscription.router, subscription.name, error})
        state

      # The handler failed; the next wake-up or poll tries again.
      {:error, error} ->
        Logger.warning(
          "Phantom.Event.Webhook #{subscription.id} could not read events: #{inspect(error)}"
        )

        state
    end
  end

  defp fetch_type(subscription) do
    case Event.fetch_type(subscription.router, subscription.name) do
      {:ok, event} -> {:ok, event}
      :error -> {:forbidden, Request.entity_not_found(%{kind: "event"})}
    end
  end

  defp fetch(event, state) do
    Event.fetch(event, state.subscription.arguments, state.cursor, state.session, [])
  rescue
    exception ->
      Logger.error(Exception.format(:error, exception, __STACKTRACE__))
      {:error, Request.internal_error("Failed to read events")}
  end

  defp deliver(state, batch) do
    state =
      if batch.truncated, do: enqueue(state, {:gap, batch.cursor}, batch.cursor), else: state

    last = length(batch.events) - 1

    state =
      batch.events
      |> Enum.with_index()
      |> Enum.reduce(state, fn {occurrence, index}, acc ->
        position = if index == last, do: batch.cursor, else: occurrence[:cursor]
        enqueue(acc, {:event, occurrence}, position)
      end)

    state =
      if batch.events == [] and not batch.truncated,
        do: enqueue_done(state, batch.cursor),
        else: state

    if batch.has_more, do: send(self(), {:phantom_event, nil, nil})
    %{state | cursor: batch.cursor}
  end

  ## Delivering

  # Every entry takes its place in the queue. One with a `nil` position, an
  # event without its own cursor in the middle of a batch, doesn't move the
  # watermark by itself.
  defp enqueue(state, message, position) do
    seq = state.seq + 1

    entry = %{
      message: message,
      position: position,
      message_id: Webhook.message_id(message_type(message)),
      attempts: 0,
      done: false
    }

    state = %{
      state
      | seq: seq,
        queue: :queue.in(seq, state.queue),
        entries: Map.put(state.entries, seq, entry)
    }

    if state.active, do: attempt(state, seq), else: %{state | paused: [seq | state.paused]}
  end

  # A batch with no events still moves the position, once every earlier entry
  # is done.
  defp enqueue_done(state, position) do
    if :queue.is_empty(state.queue) do
      advance(state, position)
    else
      seq = state.seq + 1

      %{
        state
        | seq: seq,
          queue: :queue.in(seq, state.queue),
          entries: Map.put(state.entries, seq, %{position: position, done: true})
      }
    end
  end

  defp message_type({:event, _occurrence}), do: nil
  defp message_type({:gap, _cursor}), do: "gap"

  defp attempt(state, seq) do
    %{subscription: subscription} = state
    entry = Map.fetch!(state.entries, seq)
    body = JSON.encode!(body(entry.message, subscription))
    secrets = secrets(state)

    task =
      Task.Supervisor.async_nolink(Phantom.Event.Tasks, fn ->
        Webhook.post(subscription, secrets, entry.message_id, body)
      end)

    entry = %{entry | attempts: entry.attempts + 1}

    %{
      state
      | tasks: Map.put(state.tasks, task.ref, seq),
        entries: %{state.entries | seq => entry}
    }
  end

  defp body({:event, occurrence}, subscription),
    do: Event.occurrence_json(subscription.name, occurrence, subscription.cursor)

  defp body({:gap, cursor}, _subscription), do: %{type: "gap", cursor: cursor}

  defp secrets(%{subscription: subscription, previous_secret: {previous, until}}) do
    if now() < until, do: [subscription.secret, previous], else: [subscription.secret]
  end

  defp secrets(%{subscription: subscription}), do: [subscription.secret]

  defp handle_result(state, seq, result) do
    entry = Map.fetch!(state.entries, seq)
    state = record(state, result)

    cond do
      match?({:ok, _answer}, result) ->
        {:noreply, done(state, seq)}

      # The endpoint refused the event for good.
      match?({:error, {:status, status}} when status in [410, 413], result) ->
        {:noreply, done(state, seq)}

      entry.attempts <= length(state.backoff) ->
        Process.send_after(self(), {:retry, seq}, Enum.at(state.backoff, entry.attempts - 1))
        maybe_suspend(state)

      # Out of attempts: given up, as far as the watermark is concerned.
      true ->
        state |> done(seq) |> maybe_suspend()
    end
  end

  defp record(state, {:ok, _answer}) do
    %{
      state
      | outcomes: [{now(), true} | state.outcomes],
        last_delivery_at: DateTime.utc_now(),
        last_error: nil,
        failed_since: nil
    }
  end

  defp record(state, result) do
    %{
      state
      | outcomes: [{now(), false} | state.outcomes],
        last_error: Webhook.category(result),
        failed_since: state.failed_since || DateTime.utc_now()
    }
  end

  defp done(state, seq) do
    entries = Map.update!(state.entries, seq, &%{&1 | done: true})
    advance_queue(%{state | entries: entries})
  end

  defp advance_queue(state) do
    with {:value, seq} <- :queue.peek(state.queue),
         %{done: true, position: position} <- Map.fetch!(state.entries, seq) do
      %{state | queue: :queue.drop(state.queue), entries: Map.delete(state.entries, seq)}
      |> advance(position)
      |> advance_queue()
    else
      _empty_or_pending -> state
    end
  end

  defp advance(state, nil), do: state
  defp advance(%{subscription: %{cursor: position}} = state, position), do: state

  defp advance(state, position) do
    subscription = %{state.subscription | cursor: position}
    save(subscription)
    %{state | subscription: subscription}
  end

  defp save(subscription) do
    store(subscription).put(subscription.router, subscription)
    :ok = Group.register(@group, key(subscription.id), %{subscription: subscription})
  end

  defp await_tasks(state, _deadline) when map_size(state.tasks) == 0, do: {:noreply, state}

  defp await_tasks(state, deadline) do
    receive do
      {ref, _result} = message when is_map_key(state.tasks, ref) ->
        await_result(handle_info(message, state), deadline)

      {:DOWN, ref, :process, _pid, _reason} = message when is_map_key(state.tasks, ref) ->
        await_result(handle_info(message, state), deadline)
    after
      max(deadline - now(), 0) -> {:noreply, state}
    end
  end

  defp await_result({:noreply, state}, deadline), do: await_tasks(state, deadline)
  defp await_result(stop, _deadline), do: stop

  ## Suspension

  defp maybe_suspend(state) do
    window_start = now() - state.suspension[:window_ms]
    outcomes = Enum.take_while(state.outcomes, fn {at, _ok?} -> at >= window_start end)
    failures = Enum.count(outcomes, fn {_at, ok?} -> not ok? end)
    state = %{state | outcomes: outcomes}

    suspend? =
      length(outcomes) >= state.suspension[:min_attempts] and
        failures / length(outcomes) > state.suspension[:failure_rate]

    cond do
      not suspend? ->
        {:noreply, state}

      # Nothing would ever reactivate it.
      is_nil(state.subscription.refresh_before) ->
        end_subscription(state, Request.callback_endpoint_error(state.last_error))

      true ->
        {:noreply, %{state | active: false}}
    end
  end

  defp reactivate(%{active: true} = state), do: state

  defp reactivate(state) do
    state = %{state | active: true, outcomes: []}

    state.paused
    |> Enum.reverse()
    |> Enum.reduce(%{state | paused: []}, &attempt(&2, &1))
    |> drain()
  end

  ## Ending

  # The subscription no longer exists. Tell the endpoint, once.
  defp end_subscription(state, error) do
    %{subscription: subscription} = state
    store(subscription).delete(subscription.router, subscription.id)
    body = JSON.encode!(%{type: "terminated", error: error})
    secrets = secrets(state)

    Task.Supervisor.start_child(Phantom.Event.Tasks, fn ->
      Webhook.post(subscription, secrets, Webhook.message_id("terminated"), body)
    end)

    {:stop, :normal, state}
  end

  ## Timers

  defp schedule_expiry(state) do
    if state.expiry, do: Process.cancel_timer(state.expiry)

    case state.subscription.refresh_before do
      nil ->
        %{state | expiry: nil}

      refresh_before ->
        ms = max(DateTime.diff(refresh_before, DateTime.utc_now(), :millisecond), 0)
        %{state | expiry: Process.send_after(self(), :expire, ms)}
    end
  end

  defp schedule_poll(state) do
    case Event.fetch_type(state.subscription.router, state.subscription.name) do
      {:ok, %Event{emit_only: false, poll_interval: interval}} ->
        %{state | poll: Process.send_after(self(), :poll, interval)}

      _ ->
        state
    end
  end

  defp status(state) do
    status = %{
      active: state.active,
      lastDeliveryAt: Webhook.iso8601(state.last_delivery_at),
      lastError: state.last_error && to_string(state.last_error)
    }

    if state.failed_since,
      do: Map.put(status, :failedSince, Webhook.iso8601(state.failed_since)),
      else: status
  end

  defp store(subscription), do: Webhook.store(subscription.router)
  defp now, do: System.monotonic_time(:millisecond)
end
