defmodule Phantom.Dashboard.History.Store do
  @moduledoc """
  Where `Phantom.Dashboard.History` keeps its entries on each node.

  There are two stores, `Phantom.Dashboard.History.ETSStore`, the default, and
  `Phantom.Dashboard.History.DETSStore`. For another, implement this behaviour and
  configure it:

      config :phantom_mcp_dashboard, :history, store: MyApp.HistoryStore

  The dashboard's application starts the store with `c:child_spec/1` and passes
  the `:name` it gave it to every other callback.

  Capture calls `c:record/2`, `c:record_elicitation/2`, `c:resolve_elicitation/3`
  and `c:update_task/3` one at a time from a process of its own. A slow
  one doesn't hold up a call, but some calls aren't recorded when it can't keep up. The
  dashboard may read while they run.
  """

  @typedoc """
  One call, as plain data. With `kind: :request` it's another request of a client, such as
  `tools/list`, and with `kind: :auth_failure` one that was turned away.

  `:at` is system time in microseconds. Every entry has a `:method`, except an auth failure.
  A store filters by the keys below and keeps any others as they are.
  """
  @type entry :: %{
          required(:at) => integer(),
          optional(:kind) => :auth_failure | :request,
          optional(:method) => String.t(),
          optional(:name) => String.t() | nil,
          optional(:session_id) => String.t() | nil,
          optional(:trace_id) => String.t() | nil,
          optional(:trace_origin) => :client | :opentelemetry | :generated | nil,
          optional(:client_name) => String.t() | nil,
          optional(:client_version) => String.t() | nil,
          optional(:principal) => String.t() | nil,
          optional(:task_id) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc """
  A question that a handler asked the client, as plain data.

  Times are system time in microseconds. `:outcome` is `nil` until it's resolved. A
  store keeps any other keys as they are.
  """
  @type elicitation :: %{
          required(:id) => String.t(),
          required(:requested_at) => integer(),
          required(:expires_at) => integer() | nil,
          optional(:outcome) => atom(),
          optional(atom()) => term()
        }

  @typedoc """
  A task, with the state that Phantom last sent of it, as plain data.

  Times are system time in microseconds. A store keeps any other keys as they are.
  """
  @type task :: %{
          required(:id) => String.t(),
          required(:status) => atom(),
          required(:sent_at) => integer(),
          optional(atom()) => term()
        }

  @typedoc """
  `:since` includes its time, and `:until` doesn't. With a `:kind` only entries of that kind
  match, and without one only calls do. The others match an entry whose
  key has that value, and `nil` one that has no such key too.
  """
  @type filter ::
          {:kind, :auth_failure | :request}
          | {:method, String.t()}
          | {:name, String.t() | nil}
          | {:session_id, String.t() | nil}
          | {:trace_id, String.t() | nil}
          | {:trace_origin, atom()}
          | {:client_name, String.t() | nil}
          | {:client_version, String.t() | nil}
          | {:principal, String.t() | nil}
          | {:task_id, String.t() | nil}
          | {:since, integer()}
          | {:until, integer()}

  @doc "Start the store under `:name`, with the options from the configuration."
  @callback child_spec(opts :: keyword()) :: Supervisor.child_spec()

  @doc """
  Save an entry, dropping the oldest past the store's bound.

  Keep the ones of each `:kind` to a bound of their own. Anyone who can reach the server can
  cause an auth failure, and a client can poll every few seconds, so they mustn't push out
  the calls.
  """
  @callback record(name :: atom(), entry()) :: :ok | {:error, term()}

  @doc "The entries that match every filter, newest first."
  @callback list(name :: atom(), [filter()]) :: [entry()]

  @doc "How many entries match every filter, by method and name."
  @callback counts(name :: atom(), [filter()]) :: %{
              {method :: String.t(), name :: String.t() | nil} => pos_integer()
            }

  @doc """
  Drop all but the newest `keep` calls, and all but as many entries of each `:kind`,
  elicitations and tasks.
  """
  @callback trim(name :: atom(), keep :: non_neg_integer()) :: :ok | {:error, term()}

  @doc """
  Save an elicitation, replacing one with the same `:id`. Past the store's bound,
  drop the oldest that has an outcome or is past its `:expires_at`, here and once one
  is resolved or lapses.
  """
  @callback record_elicitation(name :: atom(), elicitation()) :: :ok | {:error, term()}

  @doc "Merge `resolution` into the elicitation with this `:id`, if it's still kept."
  @callback resolve_elicitation(
              name :: atom(),
              id :: String.t(),
              resolution :: %{
                required(:outcome) => atom(),
                required(:resolved_at) => integer()
              }
            ) :: :ok | {:error, term()}

  @doc "Every elicitation, newest first."
  @callback elicitations(name :: atom()) :: [elicitation()]

  @doc """
  Save the task that `fun` returns for the one with this `id`, or for `nil`. Past the
  store's bound, drop the one whose `:sent_at` is the oldest.
  """
  @callback update_task(name :: atom(), id :: String.t(), fun :: (task() | nil -> task())) ::
              :ok | {:error, term()}

  @doc "Every task, the last sent first."
  @callback tasks(name :: atom()) :: [task()]
end
