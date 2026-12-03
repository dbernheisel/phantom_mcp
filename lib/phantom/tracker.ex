phoenix_tracker_available? =
  Code.ensure_loaded?(Phoenix.Tracker) and Code.ensure_loaded?(Phoenix.PubSub)

defmodule Phantom.Tracker do
  @moduledoc """
  Track open streams so that notifications and requests can be sent to clients.

  Add to your supervision tree:

      {Phoenix.PubSub, name: MyApp.PubSub},
      {Phantom.Tracker, [name: Phantom.Tracker, pubsub_server: MyApp.PubSub]},

  For example, a request may need to elicit more input from the client, so the
  first request stream will remain open, and the notification stream will send
  and new request to the client, and the client will POST its response. The
  new response connection will notify the first request connection with the result
  and the tool can continue with the elicited information.

  See the [Deployment](deployment.md#persistent-streams) guide for more information.
  """

  if phoenix_tracker_available? do
    Code.eval_quoted(quote(do: use(Phoenix.Tracker)), [], __ENV__)
  end

  @available phoenix_tracker_available?
  @sessions "phantom:sessions"
  @requests "phantom:requests"
  @resources "phantom:resources"
  @tasks "phantom:tasks"

  def available?, do: @available
  def resource_subscription_topic, do: @resources
  def requests_topic, do: @requests
  def sessions_topic, do: @sessions

  @doc false
  if @available do
    def start_link(opts) do
      opts = Keyword.merge([name: __MODULE__], opts)
      Phantom.SessionMeta.listen(Keyword.fetch!(opts, :pubsub_server))
      Phantom.Event.Buffer.listen(Keyword.fetch!(opts, :pubsub_server))
      Phoenix.Tracker.start_link(__MODULE__, opts, opts)
    end
  else
    def start_link(_opts), do: :error
  end

  @doc false
  if @available do
    def init(opts) do
      server = Keyword.fetch!(opts, :pubsub_server)
      {:ok, %{pubsub_server: server, node_name: Phoenix.PubSub.node_name(server)}}
    end
  else
    def init(_opts), do: :ignore
  end

  @doc "Track a request PID"
  if @available do
    def track_request(pid, request_id, meta \\ %{}) do
      Phoenix.Tracker.track(__MODULE__, pid, @requests, request_id, Map.put(meta, :pid, pid))
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end
  else
    def track_request(_pid, _request_id, _meta \\ %{}), do: {:error, :not_available}
  end

  @doc """
  Claim an in-flight JSON-RPC request for a session to prevent
  double-dispatch when the same `tools/call` lands on two nodes
  (e.g. proxy retry). Returns `:ok` if the claim is held by this
  node alone, `:duplicate` if another node has already claimed it.

  Stored on the `#{@requests}` topic alongside server-initiated
  request tracking. The `{:in_flight, session_id, request_id}`
  tuple key never collides with elicitation keys (binaries), so
  both kinds of tracking share one replication stream.

  The check is best-effort against Phoenix.Tracker replication
  lag: two nodes racing can both see `:ok`. Callers should
  treat this as a hint and combine with deterministic request
  IDs for defence in depth.
  """
  if @available do
    def track_in_flight(session_id, request_id) do
      key = in_flight_key(session_id, request_id)

      case Phoenix.Tracker.get_by_key(__MODULE__, @requests, key) do
        [] ->
          case Phoenix.Tracker.track(__MODULE__, self(), @requests, key, %{
                 type: :in_flight,
                 pid: self()
               }) do
            {:ok, _} -> :ok
            _ -> :duplicate
          end

        _entries ->
          :duplicate
      end
    rescue
      _ -> :ok
    end
  else
    def track_in_flight(_session_id, _request_id), do: :ok
  end

  @doc false
  # The process running a session's request, while it is in flight.
  if @available do
    def in_flight(session_id, request_id) do
      case Phoenix.Tracker.get_by_key(
             __MODULE__,
             @requests,
             in_flight_key(session_id, request_id)
           ) do
        [{_key, %{pid: pid}} | _] -> pid
        [] -> nil
      end
    rescue
      _ -> nil
    end
  else
    def in_flight(_session_id, _request_id), do: nil
  end

  @doc "Release an in-flight claim taken by `track_in_flight/2`."
  if @available do
    def untrack_in_flight(session_id, request_id) do
      Phoenix.Tracker.untrack(
        __MODULE__,
        self(),
        @requests,
        in_flight_key(session_id, request_id)
      )

      :ok
    rescue
      _ -> :ok
    end
  else
    def untrack_in_flight(_session_id, _request_id), do: :ok
  end

  # Tuple keys never collide with the binary/number keys that
  # `track_request/3` uses for server-initiated requests, so
  # both kinds of tracking can share the `#{@requests}` topic
  # and its single replication stream.
  defp in_flight_key(session_id, request_id),
    do: {:in_flight, session_id, request_id}

  @doc "Track a session PID"
  if @available do
    require Logger

    def track_session(pid, session_id, meta \\ %{}) do
      Phoenix.Tracker.track(__MODULE__, pid, @sessions, session_id, Map.put(meta, :pid, pid))
    rescue
      _ ->
        if not warned?() do
          Logger.warning(
            "Phoenix.PubSub is available, but Phantom.Tracker is not in the supervision tree. Please add this to your supervision tree: `{Phantom.Tracker, [name: Phantom.Tracker, pubsub_server: MyApp.PubSub]}`"
          )
        end

        {:error, :tracker_not_in_supervision_tree}
    end

    defp warned? do
      :persistent_term.get({Phantom.Tracker, :warned}, false) == true ||
        :persistent_term.put({Phantom.Tracker, :warned}, true) != :ok
    end
  else
    def track_session(_pid, _session_id, _meta \\ %{}), do: {:error, :not_available}
  end

  @doc "Update metadata for a tracked session.

  Falls back to process dictionary when Phoenix.Tracker is not tracking
  (e.g. stdio transport).
  "
  if @available do
    def update_session_meta(session_id, meta) do
      case Phoenix.Tracker.get_by_key(__MODULE__, @sessions, session_id) do
        [{_key, %{pid: pid} = existing_meta} | _] ->
          Phoenix.Tracker.update(
            __MODULE__,
            pid,
            @sessions,
            session_id,
            Map.merge(existing_meta, meta)
          )

        _ ->
          update_local_session_meta(meta)
      end
    rescue
      _ -> update_local_session_meta(meta)
    end
  else
    def update_session_meta(_session_id, meta), do: update_local_session_meta(meta)
  end

  @doc "Get metadata for a tracked session.

  Falls back to process dictionary when Phoenix.Tracker is not tracking.
  "
  if @available do
    def get_session_meta(session_id) do
      case Phoenix.Tracker.get_by_key(__MODULE__, @sessions, session_id) do
        [] ->
          Process.get(:phantom_session_meta, %{})

        entries ->
          # Merge all entries — the initialize entry has client_capabilities,
          # a GET entry may not. Merging ensures we find capabilities regardless
          # of which entry appears first.
          Enum.reduce(entries, %{}, fn {_key, meta}, acc -> Map.merge(acc, meta) end)
      end
    rescue
      _ -> Process.get(:phantom_session_meta, %{})
    end
  else
    def get_session_meta(_session_id), do: Process.get(:phantom_session_meta, %{})
  end

  defp update_local_session_meta(meta) do
    existing = Process.get(:phantom_session_meta, %{})
    Process.put(:phantom_session_meta, Map.merge(existing, meta))
    :ok
  end

  @doc "Return all tracked streams for a given session ID (across all nodes)"
  if @available do
    def list_session_streams(session_id) do
      Phoenix.Tracker.get_by_key(__MODULE__, @sessions, session_id)
    rescue
      _ -> []
    end
  else
    def list_session_streams(_session_id), do: []
  end

  @doc "Return a list of all open sessions"
  if @available do
    def list_sessions do
      Phoenix.Tracker.list(__MODULE__, @sessions)
    rescue
      _ -> []
    catch
      :exit, _ -> []
    end
  else
    def list_sessions, do: []
  end

  @doc "Return a list of all open requests"
  if @available do
    def list_requests do
      Phoenix.Tracker.list(__MODULE__, @requests)
    rescue
      _ -> []
    end
  else
    def list_requests, do: []
  end

  @doc "Return a list of all listening for resources"
  if @available do
    def list_resource_listeners do
      Phoenix.Tracker.list(__MODULE__, @resources)
    rescue
      _ -> []
    end
  else
    def list_resource_listeners, do: []
  end

  @doc "Return a list of all listening for task status notifications"
  if @available do
    def list_task_listeners do
      Phoenix.Tracker.list(__MODULE__, @tasks)
    rescue
      _ -> []
    end
  else
    def list_task_listeners, do: []
  end

  @doc "Fetch the PID of the open request by ID"
  def get_request(%Phantom.Request{id: request_id}), do: get_request(request_id)

  if @available do
    def get_request(request_id) do
      case Phoenix.Tracker.get_by_key(__MODULE__, @requests, request_id) do
        [{_key, %{pid: pid}} | _] -> pid
        _ -> nil
      end
    rescue
      _ -> nil
    end
  else
    def get_request(_request_id), do: nil
  end

  @doc "Fetch the full metadata map of the open request by ID"
  def get_request_meta(%Phantom.Request{id: request_id}), do: get_request_meta(request_id)

  if @available do
    def get_request_meta(request_id) do
      case Phoenix.Tracker.get_by_key(__MODULE__, @requests, request_id) do
        [{_key, meta} | _] -> meta
        _ -> nil
      end
    rescue
      _ -> nil
    end
  else
    def get_request_meta(_request_id), do: nil
  end

  @doc "Fetch the PID of the open session by ID"
  def get_session(%Phantom.Session{id: session_id}), do: get_session(session_id)

  if @available do
    def get_session(session_id) do
      case Phoenix.Tracker.get_by_key(__MODULE__, @sessions, session_id) do
        [{_key, %{pid: pid}} | _] -> pid
        _ -> nil
      end
    rescue
      _ -> nil
    end
  else
    def get_session(_session_id), do: nil
  end

  # The Tracker replicates a session stream to other nodes eventually. Its
  # PubSub topic reaches the stream on every node immediately, so messages
  # for a session that this node cannot find yet are sent through it.

  @doc false
  def session_topic(session_id), do: "phantom:session:#{session_id}"

  # A stateless `subscriptions/listen` stream has no session, so the client
  # names it by its request id. The principal keeps clients apart.
  defp listen_topic(principal, request_id) do
    key = :crypto.hash(:sha256, :erlang.term_to_binary({principal, request_id}))
    "phantom:listen:" <> Base.url_encode64(key, padding: false)
  end

  defp request_topic(session_id, request_id) do
    key = :crypto.hash(:sha256, :erlang.term_to_binary({session_id, request_id}))
    "phantom:request:" <> Base.url_encode64(key, padding: false)
  end

  defp client_response_topic(request_id), do: "phantom:client_response:#{request_id}"

  if @available do
    @doc false
    def subscribe_session(nil, _session_id), do: :ok

    # Subscribing twice would deliver every message twice.
    def subscribe_session(pubsub, session_id) do
      topic = session_topic(session_id)
      Phoenix.PubSub.unsubscribe(pubsub, topic)
      Phoenix.PubSub.subscribe(pubsub, topic)
    end

    @doc false
    def call_session(pubsub, session_id, message, timeout \\ 5_000)
    def call_session(nil, _session_id, _message, _timeout), do: :error

    def call_session(pubsub, session_id, message, timeout) do
      # A `:reply` alias accepts only the first reply, should more than one
      # stream answer.
      reply_to = Process.alias([:reply])
      call = {:"$gen_call", {reply_to, reply_to}, message}
      deadline = System.monotonic_time(:millisecond) + timeout
      await_session_reply(pubsub, session_id, call, reply_to, deadline, 50)
    end

    # A client may send a request before its GET stream subscribes, and a
    # broadcast reaches only current subscribers, so the call repeats.
    defp await_session_reply(pubsub, session_id, call, reply_to, deadline, interval) do
      Phoenix.PubSub.broadcast_from(pubsub, self(), session_topic(session_id), call)
      remaining = deadline - System.monotonic_time(:millisecond)

      receive do
        {^reply_to, reply} -> reply
      after
        max(min(interval, remaining), 0) ->
          if remaining > interval,
            do: await_session_reply(pubsub, session_id, call, reply_to, deadline, interval * 2),
            else: give_up(reply_to)
      end
    end

    defp give_up(reply_to) do
      Process.unalias(reply_to)
      :error
    end

    @doc false
    def subscribe_listen(nil, _principal, _request_id), do: :ok

    def subscribe_listen(pubsub, principal, request_id),
      do: Phoenix.PubSub.subscribe(pubsub, listen_topic(principal, request_id))

    @doc false
    def cast_listen(nil, _principal, _request_id, _message), do: :ok

    def cast_listen(pubsub, principal, request_id, message) do
      Phoenix.PubSub.broadcast(
        pubsub,
        listen_topic(principal, request_id),
        {:"$gen_cast", message}
      )
    end

    @doc false
    def subscribe_client_response(nil, _request_id), do: :ok

    def subscribe_client_response(pubsub, request_id) do
      Phoenix.PubSub.subscribe(pubsub, client_response_topic(request_id))
    rescue
      ArgumentError -> :ok
    end

    @doc false
    def unsubscribe_client_response(nil, _request_id), do: :ok

    def unsubscribe_client_response(pubsub, request_id) do
      Phoenix.PubSub.unsubscribe(pubsub, client_response_topic(request_id))
    rescue
      ArgumentError -> :ok
    end

    @doc false
    def cast_client_response(pubsub, request_id, response) do
      Phoenix.PubSub.broadcast(
        pubsub,
        client_response_topic(request_id),
        {:phantom_client_response, request_id, response}
      )
    end

    @doc false
    def subscribe_request(nil, _session_id, _request_id), do: :ok

    # Progress is best-effort, so a missing PubSub must not fail the request.
    def subscribe_request(pubsub, session_id, request_id) do
      Phoenix.PubSub.subscribe(pubsub, request_topic(session_id, request_id))
    rescue
      ArgumentError -> :ok
    end

    @doc false
    def cast_request(pubsub, session_id, request_id, message) do
      Phoenix.PubSub.broadcast(
        pubsub,
        request_topic(session_id, request_id),
        {:"$gen_cast", message}
      )
    end

    @doc false
    def cast_session(nil, _session_id, _message), do: :ok

    def cast_session(pubsub, session_id, message),
      do: Phoenix.PubSub.broadcast(pubsub, session_topic(session_id), {:"$gen_cast", message})
  else
    def subscribe_session(_pubsub, _session_id), do: :ok
    def call_session(_pubsub, _session_id, _message, _timeout \\ 5_000), do: :error
    def cast_session(_pubsub, _session_id, _message), do: :ok
    def subscribe_listen(_pubsub, _principal, _request_id), do: :ok
    def cast_listen(_pubsub, _principal, _request_id, _message), do: :ok
    def subscribe_request(_pubsub, _session_id, _request_id), do: :ok
    def subscribe_client_response(_pubsub, _request_id), do: :ok
    def unsubscribe_client_response(_pubsub, _request_id), do: :ok
    def cast_client_response(_pubsub, _request_id, _response), do: :ok
    def cast_request(_pubsub, _session_id, _request_id, _message), do: :ok
  end

  @doc "Untrack the processe for everything"
  if @available do
    def untrack(pid), do: Phoenix.Tracker.untrack(__MODULE__, pid)
  else
    def untrack(_pid), do: :ok
  end

  @doc "Untrack any processes for the session"
  def untrack_session(%Phantom.Session{id: session_id}), do: untrack_session(session_id)

  if @available do
    def untrack_session(session_id) do
      tracked =
        try do
          Phoenix.Tracker.get_by_key(__MODULE__, @sessions, session_id)
        rescue
          _ -> []
        end

      Enum.each(tracked, fn {_key, %{pid: pid}} -> Phoenix.Tracker.untrack(__MODULE__, pid) end)

      :ok
    rescue
      _ -> :ok
    end
  else
    def untrack_session(_session_id), do: :ok
  end

  @doc "Untrack any processes for the request"
  def untrack_request(%Phantom.Request{id: request_id}), do: untrack_request(request_id)

  if @available do
    def untrack_request(request_id) do
      tracked =
        try do
          Phoenix.Tracker.get_by_key(__MODULE__, @requests, request_id)
        rescue
          _ -> []
        end

      Enum.each(tracked, fn {_key, %{pid: pid}} -> Phoenix.Tracker.untrack(__MODULE__, pid) end)

      :ok
    rescue
      _ -> :ok
    end
  else
    def untrack_request(_request_id), do: :ok
  end

  @doc "Subscribe the process to resource notifications from the PubSub on topic #{inspect(@resources)}"
  if @available do
    def subscribe_resource({uri, params, %Phantom.ResourceTemplate{name: template_name}}) do
      Phoenix.Tracker.track(__MODULE__, self(), @resources, uri, %{
        pid: self(),
        resource: {uri, params, template_name}
      })
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end

    def subscribe_resource(uri) do
      Phoenix.Tracker.track(__MODULE__, self(), @resources, uri, %{pid: self()})
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end
  else
    def subscribe_resource(_uri), do: {:error, :not_available}
  end

  @doc false
  if @available do
    def subscribe_task(task_id) do
      Phoenix.Tracker.track(__MODULE__, self(), @tasks, task_id, %{pid: self()})
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end
  else
    def subscribe_task(_task_id), do: {:error, :not_available}
  end

  @doc false
  if @available do
    def unsubscribe_task(task_id) do
      Phoenix.Tracker.untrack(__MODULE__, self(), @tasks, task_id)
    rescue
      _ -> :ok
    end
  else
    def unsubscribe_task(_task_id), do: :ok
  end

  @doc "Unsubscribe the process to resource notifications from the PubSub on topic #{inspect(@resources)}"
  if @available do
    def unsubscribe_resource(uri) do
      Phoenix.Tracker.untrack(__MODULE__, self(), @resources, uri)
    rescue
      _ -> :ok
    end
  else
    def unsubscribe_resource(_uri), do: {:error, :not_available}
  end

  @doc """
  Notify listening MCP sessions that a batch of resources has updated.

  Prefer this function for write batches. Collect the changed resource URIs in application code
  and call it once after the write succeeds. Phantom deduplicates the URIs, groups them by
  subscribed session, and performs one authorization callback per session before emitting the
  protocol's individual `notifications/resources/updated` messages.

  This function intentionally does not collect calls over a hidden time window. Keeping collection
  in application code preserves transaction boundaries and gives the authorization callback the
  largest useful batch.

  Returns the number of subscribed session processes that received the batch for authorization.
  This is not the number of resource notifications ultimately authorized and emitted.
  """
  @spec notify_resources_updated([String.t()]) ::
          {:ok, non_neg_integer()} | {:error, :tracker_not_in_supervision_tree}
  if @available do
    def notify_resources_updated(uris) when is_list(uris) do
      listeners =
        uris
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.reduce(%{}, fn uri, listeners ->
          tracked =
            try do
              Phoenix.Tracker.get_by_key(__MODULE__, @resources, uri)
            rescue
              _ -> []
            end

          Enum.reduce(tracked, listeners, fn {_key, %{pid: pid} = meta}, listeners ->
            resource = Map.get(meta, :resource, uri)

            Map.update(listeners, pid, [resource], &[resource | &1])
          end)
        end)

      Enum.each(listeners, fn {pid, resources} ->
        resources =
          resources
          |> Enum.reverse()
          |> Enum.uniq_by(fn
            {uri, _params, _template} -> uri
            uri -> uri
          end)

        GenServer.cast(pid, {:resources_updated, resources})
      end)

      {:ok, map_size(listeners)}
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end
  else
    def notify_resources_updated(_uris), do: {:ok, 0}
  end

  @doc """
  Notify clients listening to a task that it changed. Call it after each
  change you store, with the task or its ID.

  Each listening stream fetches the task with `c:Phantom.Router.get_task/2`
  and sends what it returns as `notifications/tasks`, so clients get the
  stored task even when notifications arrive out of order. Returns the number
  of listening streams.
  """
  @spec notify_task_updated(Phantom.Tasks.t() | String.t()) ::
          {:ok, non_neg_integer()} | {:error, :tracker_not_in_supervision_tree}
  def notify_task_updated(%Phantom.Tasks{id: task_id}), do: notify_task_updated(task_id)

  if @available do
    def notify_task_updated(task_id) when is_binary(task_id) do
      pids =
        __MODULE__
        |> Phoenix.Tracker.get_by_key(@tasks, task_id)
        |> Enum.map(fn {_key, %{pid: pid}} -> pid end)
        |> Enum.uniq()

      Enum.each(pids, &GenServer.cast(&1, {:task_updated, task_id}))
      {:ok, length(pids)}
    rescue
      _ -> {:error, :tracker_not_in_supervision_tree}
    end
  else
    def notify_task_updated(task_id) when is_binary(task_id), do: {:ok, 0}
  end

  @doc "Convenience wrapper for notifying sessions about one updated resource"
  @spec notify_resource_updated(String.t()) ::
          {:ok, non_neg_integer()} | {:error, :tracker_not_in_supervision_tree}
  def notify_resource_updated(uri), do: notify_resources_updated([uri])

  @doc "Notify any listening MCP sessions that the list of tools has updated"
  if @available do
    def notify_tool_list do
      {:ok,
       Enum.count(list_sessions(), fn {session_id, _} ->
         if pid = get_session(session_id), do: GenServer.cast(pid, :tools_updated)
       end)}
    end
  else
    def notify_tool_list, do: {:ok, 0}
  end

  @doc "Notify any listening MCP sessions that the list of prompts has updated"
  if @available do
    def notify_prompt_list do
      {:ok,
       Enum.count(list_sessions(), fn {session_id, _} ->
         if pid = get_session(session_id), do: GenServer.cast(pid, :prompts_updated)
       end)}
    end
  else
    def notify_prompt_list, do: {:ok, 0}
  end

  @doc "Notify any listening MCP sessions that the list of event types has updated"
  if @available do
    def notify_event_list do
      {:ok,
       Enum.count(list_sessions(), fn {session_id, _} ->
         if pid = get_session(session_id), do: GenServer.cast(pid, :events_updated)
       end)}
    rescue
      _ -> {:ok, 0}
    end
  else
    def notify_event_list, do: {:ok, 0}
  end

  @doc "Notify any listening MCP sessions that the list of prompts has updated"
  if @available do
    def notify_resource_list do
      {:ok,
       Enum.count(list_sessions(), fn {session_id, _} ->
         if pid = get_session(session_id), do: GenServer.cast(pid, :resources_updated)
       end)}
    end
  else
    def notify_resource_list, do: {:ok, 0}
  end

  @doc "Notify tracked sessions that a URL elicitation has completed"
  if @available do
    def notify_elicitation_complete(elicitation_id) do
      tracked =
        try do
          Phoenix.Tracker.get_by_key(__MODULE__, @requests, elicitation_id)
        rescue
          _ -> []
        end

      Enum.each(tracked, fn {_key, %{type: :elicitation, pid: pid}} ->
        GenServer.cast(pid, {:send, Phantom.Request.elicitation_complete(elicitation_id)})
        Phoenix.Tracker.untrack(__MODULE__, pid, @requests, elicitation_id)
      end)

      {:ok, length(tracked)}
    end
  else
    def notify_elicitation_complete(_elicitation_id), do: {:ok, 0}
  end

  @doc false
  if @available do
    def handle_diff(diff, state) do
      for {topic, {joins, leaves}} <- diff do
        for {key, meta} <- joins do
          msg = {:join, key, meta}
          Phoenix.PubSub.direct_broadcast!(state.node_name, state.pubsub_server, topic, msg)
        end

        for {key, meta} <- leaves do
          msg = {:leave, key, meta}
          Phoenix.PubSub.direct_broadcast!(state.node_name, state.pubsub_server, topic, msg)
        end
      end

      {:ok, state}
    end
  else
    def handle_diff(_diff, state), do: {:ok, state}
  end
end
