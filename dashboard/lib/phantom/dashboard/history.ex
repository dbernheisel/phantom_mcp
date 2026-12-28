defmodule Phantom.Dashboard.History do
  @moduledoc """
  A bounded history of MCP calls on this node, for the dashboard's pages.

  It starts with the `phantom_mcp_dashboard` application. By default
  `Phantom.Dashboard.History.ETSStore` keeps the latest 1,000 entries in
  memory, and they are lost when the node restarts. To keep them across
  restarts, use `Phantom.Dashboard.History.DETSStore`:

      config :phantom_mcp_dashboard, :history,
        store: Phantom.Dashboard.History.DETSStore,
        path: "/var/lib/my_app/history.dets",
        max_entries: 5_000

  `:store` is any module that implements `Phantom.Dashboard.History.Store`, and
  the other options are the store's own. They are read when the application
  starts.

  Past `:max_entries`, each new entry drops the oldest one. The bound counts
  entries, not bytes, so what each entry holds decides how much memory the
  history takes. As many other requests, auth failures, elicitations and tasks are kept
  beside them, and the elicitations that still wait for an answer are kept past the bound.

  Each node keeps its own history, and nothing is shared between nodes. To read
  another node's, call it there, if it runs `phantom_mcp_dashboard` too:

      :erpc.call(node, Phantom.Dashboard.History, :list, [[method: "tools/call"]])

  ## Capture

  Nothing is recorded until you turn capture on:

      config :phantom_mcp_dashboard, :history, capture: true

  This is read when the application starts too. The history then has an entry for
  each of these, newest first:

    * A `tools/call`, `prompts/get` or `resources/read` request, once it's answered,
      cancelled or raises.
    * A task's state that was pushed to a client, with the method
      `"notifications/tasks"`.
    * An A2A request, named by its agent, which is its `:agent_id` too.
    * Each attempt to deliver an A2A push, with the method `"a2a/push"` and the
      webhook's host as its name. A retry is another entry with the same `:task_id`
      and `:config_id`. A push that was dropped without an attempt is one entry.

  A question that a handler asks the client and waits for is an elicitation, listed
  by `elicitations/1` with the call's `:name` and `:request_id`. It has the question's
  message as the handler wrote it.

  A task that a tool answered with is listed by `tasks/0`, with the state that a client
  was last told. That includes the answers to `tasks/get`.

  ### Other requests

  Each other request that's answered, such as `initialize`, `tools/list` or `tasks/get`, is
  an entry with `kind: :request`, which `list/1` has only when you ask for that kind. They
  have a bound of their own, so that a client that polls a task every few seconds never
  pushes a call out of the history. They have the keys of a call below, without `:params`
  and `:request_size`.

  ### Requests turned away

  Those that `m:Phantom.Plug#module-rejected-requests` refuses are recorded only when you turn
  that on beside `:capture`, since they say who was turned away:

      config :phantom_mcp_dashboard, :history, capture: true, auth_failures: true

  Each is an entry with `kind: :auth_failure`, which `list/1` has only when you ask for that
  kind. They have a bound of their own, so that a client that's refused over and over never
  pushes a call out of the history:

    * `:at` - when, in microseconds of system time.
    * `:reason` - as `m:Phantom.Plug#module-rejected-requests` has them, such as
      `:unauthorized`, or your application's own, such as `:rate_limited`.
    * `:status` - the HTTP status it was answered with.
    * `:path` - where your router forwards to Phantom.
    * `:origin` - the one that was refused, as the client sent it, when that's the reason.

  ### The text of errors

  The text that a client got with an error is recorded only when you turn that on beside
  `:capture`, since nothing marks what's sensitive in what a tool answers:

      config :phantom_mcp_dashboard, :history, capture: true, error_messages: true

  ### What a call has

  A call has these keys besides the ones of `t:Phantom.Dashboard.History.Store.entry/0`:

    * `:duration_us` - from when Phantom read the request, in microseconds.
    * `:outcome` - `:ok`, `:tool_error`, `:jsonrpc_error`, `:exception`,
      `:input_required` when it answered with a question, or `:cancelled`. For an A2A
      push, `:delivery_failed` or `:dropped`.
    * `:error_code` - of a JSON-RPC error, or a webhook's HTTP status.
    * `:error_message` - only with `:error_messages`: the text of a tool's error, or the
      message of a JSON-RPC error, up to 10 KB.
    * `:params` and `:request_size` - its name and arguments, or a resource's template
      as its `"uri"`, and their bytes as JSON.
    * `:response_size` - in bytes, or `nil` when there was no response.
    * `:principal` - who called, as your router set it with
      `Phantom.Session.put_principal/2`, or `nil`.
    * `:protocol_version`, and `:client_name` and `:client_version`, which nothing
      verifies.
    * `:task_id` and `:task_status` - of the task it answered with.
    * `:mcp_session_id` - the `mcp-session-id` header that a client on MCP `2026-07-28`
      sent all the same, or `nil`. It's then the `:session_id` too. Without it, each request
      of that client has a `:session_id` of its own, so group its calls by `:principal`
      and `:client_name`, or by `:trace_id`.
    * `:trace_id`, `:span_id`, `:parent_span_id` and `:trace_origin`. Your tracing tool
      doesn't know a trace whose origin is `:generated`.
    * `:error_class` and `:stacktrace` - only for an exception. A frame has a `:module`,
      `:function`, `:arity`, `:file` and `:line`.

  `m:Phantom.Router#module-the-end-of-a-request` says where they come from. An A2A
  entry has no trace, client, session or params. An A2A push has these keys too:

    * `:update` - what was pushed: `:status`, `:artifact`, `:task` or `:message`.
    * `:attempt` and `:retries_left` - as `Phantom.A2A.Push` has them.
    * `:error_class` - why an attempt failed, such as `"timeout"` or `"http_5xx"`, or why
      the push was dropped: `"queue_full"` or `"not_started"`.

  ### Sensitive values

  Capture never stores:

    * The value of a field declared with `redact: true`.
    * A resource's URI, whose parameters can't be redacted, only its template, such as
      `myapp://orders/{id}`.
    * A client's answer to an elicitation, or the request's `_meta`.
    * An A2A message, or more of a webhook's URL than its host.
    * The text of an error that a client got, unless you turn on `:error_messages`.
    * An exception's text, which can hold any of these, or the arguments in its stack
      trace.
    * A token or a header of a request that was turned away, except for an origin that was
      refused.

  It does store the other arguments of a tool or prompt, up to the size of a request. A
  task's ID acts as a bearer token, so protect the history as you do your logs.

  ### A slow or failing store

  A call never waits for the store. One process per node records what happened, in
  order and shortly after, so an entry can show up a moment after its answer. When the
  store raises or returns an error, that entry is lost and the error is logged. When
  1,000 calls are waiting for a slow store, further ones are dropped until it catches up, and
  that's logged too. Requests that were turned away, and those that aren't calls, are each
  dropped once 100 of them are waiting, and take no room from the calls.

  You can also record entries of your own with `record/1`. They're stored as they are,
  with a `:seq` that puts those with the same time in order, so leave out or mask sensitive
  values first.
  """

  alias Phantom.Dashboard.History.DETSStore
  alias Phantom.Dashboard.History.ETSStore
  alias Phantom.Dashboard.History.Store
  alias Phantom.Dashboard.History.Table
  alias Phantom.Dashboard.History.TaskStates

  @doc false
  def child_spec(config) do
    {store, opts} = Keyword.pop(config, :store, ETSStore)

    opts
    |> Keyword.drop([:capture, :auth_failures, :error_messages])
    |> Keyword.put(:name, __MODULE__)
    |> store.child_spec()
    |> Supervisor.child_spec(id: __MODULE__)
  end

  @doc """
  Record an entry, dropping the oldest past the bound.

      Phantom.Dashboard.History.record(%{
        at: System.system_time(:microsecond),
        method: "tools/call",
        name: "greet",
        session_id: session.id,
        duration_us: 12_000
      })
  """
  def record(entry) do
    entry = Map.put(entry, :seq, System.unique_integer([:monotonic, :positive]))
    store().record(__MODULE__, entry)
  end

  @doc """
  The entries that match every filter, newest first.

  Filters:

    * `:kind` - `:request` for the requests that aren't calls, or `:auth_failure` for those
      that were turned away. Without it, the calls.
    * `:method` - the MCP method, such as `"tools/call"`.
    * `:name` - what was called, such as a tool's name.
    * `:session_id` - the session that called it.
    * `:trace_id` - the trace it's part of.
    * `:trace_origin` - `:client`, `:opentelemetry` or `:generated`.
    * `:client_name` and `:client_version` - the client's application, as it reports
      itself.
    * `:principal` - who called.
    * `:task_id` - the task it answered with, or whose state was sent.
    * `:since` - at this time or later, in microseconds of system time.
    * `:until` - before this time, in microseconds of system time.
  """
  def list(filters \\ []), do: store().list(__MODULE__, filters)

  @doc """
  How many entries match every filter, by method and name.

  Takes the filters of `list/1`.

      Phantom.Dashboard.History.counts(session_id: "s1")
      #=> %{{"tools/call", "greet"} => 3, {"prompts/get", "review"} => 1}
  """
  def counts(filters \\ []), do: store().counts(__MODULE__, filters)

  @doc """
  Drop all but the newest `keep` calls, and all but as many other requests, auth failures,
  tasks, and elicitations, waiting or not. `trim(0)` clears the history.
  """
  def trim(keep), do: store().trim(__MODULE__, keep)

  @doc """
  Record a question that a handler asked the client, replacing one with the same `:id`.
  See `t:Phantom.Dashboard.History.Store.elicitation/0`.

  Past the bound, the oldest is dropped, but not one that's still waiting.
  """
  def record_elicitation(elicitation),
    do: store().record_elicitation(__MODULE__, elicitation)

  @doc "Record how an elicitation ended, with its `:outcome` and `:resolved_at`."
  def resolve_elicitation(id, resolution),
    do: store().resolve_elicitation(__MODULE__, id, resolution)

  @doc """
  The elicitations, newest first, each with a `:status`:

    * `:waiting` - it has no outcome yet.
    * `:resolved` - it has an `:outcome`, at `:resolved_at`.
    * `:lapsed` - it has no outcome, and is past its `:expires_at`. Its call was
      cancelled, the node stopped, or its outcome couldn't be recorded.

  Give a `:status` to list only those:

      Phantom.Dashboard.History.elicitations(status: :waiting)
  """
  def elicitations(filters \\ []) do
    filters = Keyword.validate!(filters, [:status])
    now = System.system_time(:microsecond)

    for elicitation <- store().elicitations(__MODULE__),
        status = status(elicitation, now),
        filters[:status] in [nil, status],
        do: Map.put(elicitation, :status, status)
  end

  defp status(%{outcome: outcome}, _now) when not is_nil(outcome), do: :resolved
  defp status(%{expires_at: at}, now) when is_integer(at) and at <= now, do: :lapsed
  defp status(_elicitation, _now), do: :waiting

  @doc """
  Record that a client was told a task's `:status`, at `:sent_at`.

      Phantom.Dashboard.History.record_task(%{
        id: task.id,
        status: :working,
        sent_at: System.system_time(:microsecond)
      })

  Any other key is kept too, until it's given again. One that was sent before what's
  already recorded only adds what that doesn't have. Past the bound, the task that was sent
  longest ago is dropped.
  """
  def record_task(%{id: id, status: _status, sent_at: _at} = sent),
    do: store().update_task(__MODULE__, id, &sent_again(&1, sent))

  defp sent_again(nil, sent), do: Map.put(sent, :states, [{sent.sent_at, sent.status}])

  # The process that sends a state times it, and records it later, so one can come after a
  # newer one.
  defp sent_again(task, sent) do
    {older, newer} = if sent.sent_at < task.sent_at, do: {sent, task}, else: {task, sent}

    older
    |> Map.merge(newer)
    |> Map.merge(last_asked(task, sent))
    |> Map.put(:states, TaskStates.add(task.states, {sent.sent_at, sent.status}))
  end

  defp last_asked(%{asked_at: one}, %{asked_at: other}), do: %{asked_at: max(one, other)}
  defp last_asked(_task, _sent), do: %{}

  @doc """
  The tasks, the one whose state was sent last first. Phantom doesn't store tasks, so each
  has the state that it last sent to a client from this node:

    * `:id` and `:status`, and `:sent_at`, when it was sent.
    * `:states` - each state that was sent, as `{sent_at, status}`, the last first. Of many
      polls that were told the same, only some are kept.
    * `:name` and `:started_at` - the tool that answered with the task, and when.
    * `:asked_at` - when a client last asked for it, with `tasks/get`.

  The last three are only there once that happened on this node.
  """
  def tasks, do: store().tasks(__MODULE__)

  @doc false
  # Whether the application turned on recording and showing the requests turned away.
  def auth_failures?, do: config()[:auth_failures] == true

  @doc false
  # Whether the application turned on recording the text of the errors clients got.
  def error_messages?, do: config()[:error_messages] == true

  @typedoc "See `t:Phantom.Dashboard.History.Store.entry/0`."
  @type entry :: Store.entry()

  @doc false
  # How many entries the store keeps. `:infinity` for another store that doesn't say.
  def max_entries do
    default =
      if store() in [ETSStore, DETSStore], do: Table.default_max_entries(), else: :infinity

    Keyword.get(config(), :max_entries, default)
  end

  defp store, do: Keyword.get(config(), :store, ETSStore)
  defp config, do: Application.get_env(:phantom_mcp_dashboard, :history, [])
end
