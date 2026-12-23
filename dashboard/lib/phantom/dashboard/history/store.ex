defmodule Phantom.Dashboard.History.Store do
  @moduledoc """
  Where `Phantom.Dashboard.History` keeps its entries on each node.

  There are two stores, `Phantom.Dashboard.History.ETSStore`, the default, and
  `Phantom.Dashboard.History.DETSStore`. For another, implement this behaviour and
  configure it:

      config :phantom_mcp_dashboard, :history, store: MyApp.HistoryStore

  The dashboard's application starts the store with `c:child_spec/1` and passes
  the `:name` it gave it to every other callback.

  `c:record/2` runs in the process that handles the call, and the dashboard may
  read while calls are recorded, so neither should wait on a single process.
  """

  @typedoc """
  One call, as plain data.

  `:at` is system time in microseconds. A store filters by the keys below and
  keeps any others as they are.
  """
  @type entry :: %{
          required(:at) => integer(),
          required(:method) => String.t(),
          optional(:name) => String.t() | nil,
          optional(:session_id) => String.t() | nil,
          optional(atom()) => term()
        }

  @typedoc "`:since` includes its time, and `:until` doesn't."
  @type filter ::
          {:method, String.t()}
          | {:name, String.t() | nil}
          | {:session_id, String.t() | nil}
          | {:since, integer()}
          | {:until, integer()}

  @doc "Start the store under `:name`, with the options from the configuration."
  @callback child_spec(opts :: keyword()) :: Supervisor.child_spec()

  @doc "Save an entry, dropping the oldest past the store's bound."
  @callback record(name :: atom(), entry()) :: :ok | {:error, term()}

  @doc "The entries that match every filter, newest first."
  @callback list(name :: atom(), [filter()]) :: [entry()]

  @doc "How many entries match every filter, by method and name."
  @callback counts(name :: atom(), [filter()]) :: %{
              {method :: String.t(), name :: String.t() | nil} => pos_integer()
            }

  @doc "Drop all but the newest `keep` entries."
  @callback trim(name :: atom(), keep :: non_neg_integer()) :: :ok | {:error, term()}
end
