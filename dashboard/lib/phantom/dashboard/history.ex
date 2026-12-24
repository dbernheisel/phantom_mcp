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
  history takes. As many elicitations and tasks are kept beside them, and the
  elicitations that still wait for an answer are kept past the bound.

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
    * An A2A request, named by its agent, and each attempt to deliver an A2A push,
      with the method `"a2a/push"` and the webhook's host as its name. A retry is
      another entry with the same `:task_id` and `:config_id`.

  A question that a handler asks the client and waits for is an elicitation, listed
  by `elicitations/1` with the call's `:name` and `:request_id`. It has the question's
  message as the handler wrote it.

  A task that a tool answered with is listed by `tasks/0`, with the state that a client
  was last told. That includes the answers to `tasks/get`, which have no entry of their
  own, as a client can poll a task every few seconds.

  A call has these keys besides the ones of `t:Phantom.Dashboard.History.Store.entry/0`:

    * `:duration_us` - from when Phantom read the request, in microseconds.
    * `:outcome` - `:ok`, `:tool_error`, `:jsonrpc_error`, `:exception`,
      `:input_required` when it answered with a question, or `:cancelled`. For an A2A
      push, `:delivery_failed`.
    * `:error_code` - of a JSON-RPC error, or a webhook's HTTP status.
    * `:params` and `:request_size` - its name and arguments, or a resource's template
      as its `"uri"`, and their bytes as JSON.
    * `:response_size` - in bytes, or `nil` when there was no response.
    * `:protocol_version`, and `:client_name` and `:client_version`, which nothing
      verifies.
    * `:task_id` and `:task_status` - of the task it answered with.
    * `:trace_id`, `:span_id`, `:parent_span_id` and `:trace_origin`. Your tracing tool
      doesn't know a trace whose origin is `:generated`. Under MCP `2026-07-28` each
      request has a session of its own, so group its calls by `:trace_id`.
    * `:error_class` and `:stacktrace` - only for an exception. A frame has a `:module`,
      `:function`, `:arity`, `:file` and `:line`.

  `m:Phantom.Router#module-the-end-of-a-request` says where they come from. An A2A
  entry has no trace, client, session or params.

  ### Sensitive values

  Capture never stores:

    * The value of a field declared with `redact: true`.
    * A resource's URI, whose parameters can't be redacted, only its template, such as
      `myapp://orders/{id}`.
    * A client's answer to an elicitation, or the request's `_meta`.
    * An A2A message, or more of a webhook's URL than its host.
    * An exception's text, which can hold any of these, or the arguments in its stack
      trace.

  It does store the other arguments of a tool or prompt, up to the size of a request. A
  task's ID acts as a bearer token, so protect the history as you do your logs.

  ### A slow or failing store

  A call never waits for the store. One process per node records what happened, in
  order and shortly after, so an entry can show up a moment after its answer. When the
  store raises or returns an error, that entry is lost and the error is logged. When
  1,000 are waiting for a slow store, further ones are dropped until it catches up, and
  that's logged too.

  You can also record entries of your own with `record/1`. They're stored as they are,
  so leave out or mask sensitive values first.
  """

  alias Phantom.Dashboard.History.DETSStore
  alias Phantom.Dashboard.History.ETSStore
  alias Phantom.Dashboard.History.Store
  alias Phantom.Dashboard.History.Table

  @doc false
  def child_spec(config) do
    {store, opts} = Keyword.pop(config, :store, ETSStore)

    opts
    |> Keyword.delete(:capture)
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
  def record(entry), do: store().record(__MODULE__, entry)

  @doc """
  The entries that match every filter, newest first.

  Filters:

    * `:method` - the MCP method, such as `"tools/call"`.
    * `:name` - what was called, such as a tool's name.
    * `:session_id` - the session that called it.
    * `:trace_id` - the trace it's part of.
    * `:trace_origin` - `:client`, `:opentelemetry` or `:generated`.
    * `:client_name` and `:client_version` - the client's application, as it reports
      itself.
    * `:task_id` - the task it answered with, or whose state was sent.
    * `:since` - at this time or later, in microseconds of system time.
    * `:until` - before this time, in microseconds of system time.
  """
  def list(filters \\ []), do: store().list(__MODULE__, filters)

  @doc """
  How many entries match every filter, by method and name.

  Takes the filters of `list/1`.

      Phantom.Dashboard.History.counts(session_id: "s1")
      #=> %{{"tools/call", "greet"} => 3, {"ping", nil} => 1}
  """
  def counts(filters \\ []), do: store().counts(__MODULE__, filters)

  @doc """
  Drop all but the newest `keep` entries, and all but as many tasks, and elicitations,
  waiting or not. `trim(0)` clears the history.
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

  defp sent_again(nil, sent),
    do: Map.merge(%{changed_at: sent.sent_at, other_sent_at: nil}, sent)

  # The process that sends a state times it, and records it later, so one can come after a
  # newer one.
  defp sent_again(%{sent_at: last} = task, %{sent_at: at} = sent) when at < last do
    sent
    |> Map.merge(task)
    |> Map.merge(sent_before(task, sent))
    |> Map.merge(last_asked(task, sent))
  end

  defp sent_again(%{status: status} = task, %{status: status} = sent), do: Map.merge(task, sent)

  defp sent_again(task, sent) do
    task
    |> Map.merge(%{changed_at: sent.sent_at, other_sent_at: task.sent_at})
    |> Map.merge(sent)
  end

  defp sent_before(%{status: status} = task, %{status: status, sent_at: at}) do
    if task.other_sent_at == nil or at > task.other_sent_at,
      do: %{changed_at: min(at, task.changed_at)},
      else: %{}
  end

  # Its status was sent again after this one, at the latest when it was sent last.
  defp sent_before(task, %{sent_at: at}) do
    %{
      other_sent_at: max(at, task.other_sent_at || at),
      changed_at: if(at < task.changed_at, do: task.changed_at, else: task.sent_at)
    }
  end

  defp last_asked(%{asked_at: one}, %{asked_at: other}), do: %{asked_at: max(one, other)}
  defp last_asked(_task, _sent), do: %{}

  @doc """
  The tasks, the one whose state was sent last first. Phantom doesn't store tasks, so each
  has the state that it last sent to a client from this node:

    * `:id` and `:status`, and `:sent_at`, when it was sent.
    * `:changed_at` - when that status was first sent, and `:other_sent_at` - when another
      one last was, or `nil`.
    * `:name` and `:started_at` - the tool that answered with the task, and when.
    * `:asked_at` - when a client last asked for it, with `tasks/get`.

  The last three are only there once that happened on this node.
  """
  def tasks, do: store().tasks(__MODULE__)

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
