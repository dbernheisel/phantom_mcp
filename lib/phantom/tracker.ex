defmodule Phantom.Tracker do
  @moduledoc """
  Track open streams so that notifications and requests can be sent to clients.

  Phantom.Tracker runs on [Group](https://hex.pm/packages/group), which
  Phantom's application starts as `Phantom.Group`. Nodes connected by Erlang
  distribution share what it tracks.

  For example, a request may need to elicit more input from the client, so the
  first request stream will remain open, and the notification stream will send
  and new request to the client, and the client will POST its response. The
  new response connection will notify the first request connection with the result
  and the tool can continue with the elicited information.

  Each entry belongs to the process that made it, which must be the caller,
  and ends when that process leaves or exits. Its `pid` is where its messages
  go: the process, or the `session.pid` of the request it is serving.

  See the [Deployment](deployment.md#persistent-streams) guide for more information.
  """

  @joined {__MODULE__, :joined}
  @address {__MODULE__, :address}
  @group Phantom.Group

  @doc false
  # Streams are always tracked now that Group is a dependency.
  def available?, do: true

  @doc false
  # Warned here, in the process building the supervision tree, rather than in
  # the supervisor that calls `start_link/1`.
  def child_spec(opts) do
    Phantom.Deprecation.warn_once(__MODULE__, opts[:pubsub_server], """
    The `Phantom.Tracker` child is deprecated and starts nothing: Phantom \
    starts Group itself. Remove it from your supervision tree. Phantom 0.11 \
    removes it.\
    """)

    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc false
  # Group needs no process of its own here. The child remains so existing
  # supervision trees keep starting.
  def start_link(_opts), do: :ignore

  @doc false
  # A process that serves one request after another receives each request's
  # messages at that request's `session.pid`, which ends with the request.
  def put_address(pid) when is_pid(pid), do: Process.put(@address, pid)

  @doc false
  def delete_address, do: Process.delete(@address)

  defp address, do: Process.get(@address, self())

  @doc "Track a request in the calling process"
  def track_request(pid, request_id, meta \\ %{}) when pid == self(),
    do: join("requests", request_id, meta)

  @doc """
  Claim an in-flight JSON-RPC request for a session to prevent
  double-dispatch when the same `tools/call` lands on two nodes
  (e.g. proxy retry). Returns `:ok` if the claim is held by this
  node alone, `:duplicate` if another node has already claimed it.

  The check is best-effort against replication lag: two nodes racing
  can both see `:ok`. Callers should treat this as a hint and combine
  with deterministic request IDs for defence in depth.
  """
  # Not `Group.register/3`: after a race it kills the losing process, here
  # the one running the request.
  def track_in_flight(session_id, request_id) do
    case entries("in_flight", {session_id, request_id}) do
      [] -> join("in_flight", {session_id, request_id}, %{type: :in_flight})
      _entries -> :duplicate
    end
  end

  @doc false
  # The process running a session's request, while it is in flight.
  def in_flight(session_id, request_id), do: first_pid("in_flight", {session_id, request_id})

  @doc "Release an in-flight claim taken by `track_in_flight/2`."
  def untrack_in_flight(session_id, request_id), do: leave("in_flight", {session_id, request_id})

  @doc "Track a session stream in the calling process"
  def track_session(pid, session_id, meta \\ %{}) when pid == self(),
    do: join("sessions", session_id, meta)

  @doc """
  Update metadata for the calling process's session stream.

  Falls back to the process dictionary when the process does not track the
  session (e.g. stdio transport).
  """
  def update_session_meta(nil, meta), do: update_local_session_meta(meta)

  def update_session_meta(session_id, meta) do
    me = address()

    case Enum.find(list_session_streams(session_id), &match?({_key, %{pid: ^me}}, &1)) do
      {_key, existing} -> join("sessions", session_id, Map.merge(existing, meta))
      nil -> update_local_session_meta(meta)
    end
  end

  @doc """
  Get metadata for a tracked session.

  Falls back to the process dictionary when the session is not tracked.
  """
  def get_session_meta(session_id) do
    case list_session_streams(session_id) do
      [] ->
        Process.get(:phantom_session_meta, %{})

      entries ->
        # Merge all entries — the initialize entry has client_capabilities,
        # a GET entry may not. Merging ensures we find capabilities regardless
        # of which entry appears first.
        Enum.reduce(entries, %{}, fn {_key, meta}, acc -> Map.merge(acc, meta) end)
    end
  end

  defp update_local_session_meta(meta) do
    existing = Process.get(:phantom_session_meta, %{})
    Process.put(:phantom_session_meta, Map.merge(existing, meta))
    :ok
  end

  @doc "Return all tracked streams for a given session ID (across all nodes)"
  def list_session_streams(session_id), do: entries("sessions", session_id)

  @doc "Return a list of all open sessions"
  def list_sessions, do: list("sessions")

  @doc "Return a list of all open requests"
  def list_requests, do: list("requests")

  @doc "Return a list of all listening for resources"
  def list_resource_listeners, do: list("resources")

  @doc "Return a list of all listening for task status notifications"
  def list_task_listeners, do: list("tasks")

  @doc "Fetch the PID of the open request by ID"
  def get_request(%Phantom.Request{id: request_id}), do: get_request(request_id)
  def get_request(request_id), do: first_pid("requests", request_id)

  @doc "Fetch the full metadata map of the open request by ID"
  def get_request_meta(%Phantom.Request{id: request_id}), do: get_request_meta(request_id)

  def get_request_meta(request_id) do
    case entries("requests", request_id) do
      [{_key, meta} | _] -> meta
      [] -> nil
    end
  end

  @doc "Fetch the PID of the open session by ID"
  def get_session(%Phantom.Session{id: session_id}), do: get_session(session_id)
  def get_session(session_id), do: first_pid("sessions", session_id)

  # A session stream may not be tracked yet, or not yet on this node, so
  # messages for a session go to the streams subscribed to it.

  @doc false
  def subscribe_session(session_id), do: join("session", session_id)

  @doc false
  # Whether the calling process is subscribed to the session, as its stream.
  def session_subscriber?(session_id),
    do: List.keymember?(members(group("session", session_id)), self(), 0)

  @doc false
  def call_session(session_id, message, timeout \\ 5_000)

  def call_session(session_id, message, timeout) do
    # A `:reply` alias accepts only the first reply, should more than one
    # stream answer.
    reply_to = Process.alias([:reply])
    call = {:"$gen_call", {reply_to, reply_to}, message}
    deadline = System.monotonic_time(:millisecond) + timeout
    await_session_reply(group("session", session_id), call, reply_to, deadline, 50)
  end

  # A client may send a request before its GET stream subscribes, and a
  # dispatch reaches only current members, so the call repeats.
  defp await_session_reply(group, call, reply_to, deadline, interval) do
    dispatch(group, call)
    remaining = deadline - System.monotonic_time(:millisecond)

    receive do
      {^reply_to, reply} -> reply
    after
      max(min(interval, remaining), 0) ->
        if remaining > interval,
          do: await_session_reply(group, call, reply_to, deadline, interval * 2),
          else: give_up(reply_to)
    end
  end

  defp give_up(reply_to) do
    Process.unalias(reply_to)
    :error
  end

  @doc false
  def cast_session(session_id, message),
    do: dispatch(group("session", session_id), {:"$gen_cast", message})

  # A stateless `subscriptions/listen` stream has no session, so the client
  # names it by its request id. The principal keeps clients apart.

  @doc false
  def subscribe_listen(principal, request_id), do: join("listen", {principal, request_id})

  @doc false
  def cast_listen(principal, request_id, message),
    do: dispatch(group("listen", {principal, request_id}), {:"$gen_cast", message})

  @doc false
  def subscribe_client_response(request_id), do: join("client_response", request_id)

  @doc false
  def unsubscribe_client_response(request_id), do: leave("client_response", request_id)

  @doc false
  def cast_client_response(request_id, response) do
    dispatch(
      group("client_response", request_id),
      {:phantom_client_response, request_id, response}
    )
  end

  @doc false
  def subscribe_request(session_id, request_id), do: join("request", {session_id, request_id})

  @doc false
  def cast_request(session_id, request_id, message),
    do: dispatch(group("request", {session_id, request_id}), {:"$gen_cast", message})

  @doc "Untrack the calling process from everything"
  def untrack(pid) when pid == self() do
    Enum.each(Process.delete(@joined) || [], &leave_group/1)
  end

  @doc "Untrack the calling process's stream for the session"
  def untrack_session(%Phantom.Session{id: session_id}), do: untrack_session(session_id)
  def untrack_session(session_id), do: leave("sessions", session_id)

  @doc "Untrack the calling process's request"
  def untrack_request(%Phantom.Request{id: request_id}), do: untrack_request(request_id)
  def untrack_request(request_id), do: leave("requests", request_id)

  @doc "Subscribe the calling process to notifications for the resource"
  def subscribe_resource({uri, params, %Phantom.ResourceTemplate{name: template_name}}),
    do: join("resources", uri, %{resource: {uri, params, template_name}})

  def subscribe_resource(uri), do: join("resources", uri)

  @doc false
  def subscribe_task(task_id), do: join("tasks", task_id)

  @doc false
  def unsubscribe_task(task_id), do: leave("tasks", task_id)

  @doc "Unsubscribe the calling process from notifications for the resource"
  def unsubscribe_resource(uri), do: leave("resources", uri)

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
  @spec notify_resources_updated([String.t()]) :: {:ok, non_neg_integer()}
  def notify_resources_updated(uris) when is_list(uris) do
    listeners =
      uris
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.reduce(%{}, fn uri, listeners ->
        Enum.reduce(entries("resources", uri), listeners, fn {_key, %{pid: pid} = meta},
                                                             listeners ->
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
  end

  @doc """
  Notify clients listening to a task that it changed. Call it after each
  change you store, with the task or its ID.

  Each listening stream fetches the task with `c:Phantom.Router.get_task/2`
  and sends what it returns as `notifications/tasks`, so clients get the
  stored task even when notifications arrive out of order. Returns the number
  of listening streams.
  """
  @spec notify_task_updated(Phantom.Tasks.t() | String.t()) :: {:ok, non_neg_integer()}
  def notify_task_updated(%Phantom.Tasks{id: task_id}), do: notify_task_updated(task_id)

  def notify_task_updated(task_id) when is_binary(task_id) do
    pids =
      "tasks"
      |> entries(task_id)
      |> Enum.map(fn {_key, %{pid: pid}} -> pid end)
      |> Enum.uniq()

    Enum.each(pids, &GenServer.cast(&1, {:task_updated, task_id}))
    {:ok, length(pids)}
  end

  @doc "Convenience wrapper for notifying sessions about one updated resource"
  @spec notify_resource_updated(String.t()) :: {:ok, non_neg_integer()}
  def notify_resource_updated(uri), do: notify_resources_updated([uri])

  @doc "Notify any listening MCP sessions that the list of tools has updated"
  def notify_tool_list, do: notify_sessions(:tools_updated)

  @doc "Notify any listening MCP sessions that the list of prompts has updated"
  def notify_prompt_list, do: notify_sessions(:prompts_updated)

  @doc "Notify any listening MCP sessions that the list of event types has updated"
  def notify_event_list, do: notify_sessions(:events_updated)

  @doc "Notify any listening MCP sessions that the list of resources has updated"
  def notify_resource_list, do: notify_sessions(:resources_updated)

  defp notify_sessions(message) do
    {:ok,
     Enum.count(list_sessions(), fn {session_id, _} ->
       if pid = get_session(session_id), do: GenServer.cast(pid, message)
     end)}
  end

  @doc "Notify tracked sessions that a URL elicitation has completed"
  def notify_elicitation_complete(elicitation_id) do
    # The session waiting on it sends the notification and stops tracking it.
    pids =
      for {_key, %{type: :elicitation, pid: pid}} <- entries("requests", elicitation_id) do
        GenServer.cast(pid, {:elicitation_complete, elicitation_id})
      end

    {:ok, length(pids)}
  end

  # Group keys are binaries that must not end in "/", which marks a prefix
  # query. Request IDs may be integers and resource URIs often end in "/", so
  # the key hashes the term, and each entry keeps the term to list it.
  defp group(namespace, term) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(term))
    prefix(namespace) <> Base.url_encode64(hash, padding: false)
  end

  defp prefix(namespace), do: "phantom:" <> namespace <> "/"

  defp join(namespace, term, meta \\ %{}) do
    group = group(namespace, term)
    :ok = join_group(group, %{key: term, meta: Map.put(meta, :pid, address())})
    Process.put(@joined, MapSet.put(Process.get(@joined, MapSet.new()), group))
    :ok
  end

  @doc false
  # The resources and tasks that the calling process's stream listens to.
  def count_listening do
    prefixes = [prefix("resources"), prefix("tasks")]
    Enum.count(Process.get(@joined, []), &String.starts_with?(&1, prefixes))
  end

  defp leave(namespace, term) do
    group = group(namespace, term)
    Process.put(@joined, MapSet.delete(Process.get(@joined, MapSet.new()), group))
    leave_group(group)
  end

  defp entries(namespace, term), do: to_entries(members(group(namespace, term)))
  defp list(namespace), do: to_entries(members(prefix(namespace)))

  defp to_entries(members),
    do: Enum.map(members, fn {_pid, %{key: key, meta: meta}} -> {key, meta} end)

  defp first_pid(namespace, term) do
    case entries(namespace, term) do
      [{_key, %{pid: pid}} | _] -> pid
      [] -> nil
    end
  end

  defp join_group(group, meta), do: Group.join(@group, group, meta)

  defp leave_group(group) do
    Group.leave(@group, group)
    :ok
  end

  defp members(group), do: Group.members(@group, group)
  defp dispatch(group, message), do: Phantom.Tracker.Relay.dispatch(group, message)
end
