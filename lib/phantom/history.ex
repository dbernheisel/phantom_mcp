defmodule Phantom.History do
  @moduledoc """
  A bounded history of MCP calls on this node.

  Phantom starts the history with its application. By default
  `Phantom.History.ETSStore` keeps the latest 1,000 entries in memory, and they
  are lost when the node restarts. To keep them across restarts, use
  `Phantom.History.DETSStore`:

      config :phantom_mcp, :history,
        store: Phantom.History.DETSStore,
        path: "/var/lib/my_app/history.dets",
        max_entries: 5_000

  `:store` is any module that implements `Phantom.History.Store`, and the other
  options are the store's own. Phantom reads them when its application starts.

  Past `:max_entries`, each new entry drops the oldest one. The bound counts
  entries, not bytes, so what each entry holds decides how much memory the
  history takes.

  Each node keeps its own history, and nothing is shared between nodes. To read
  another node's, call it there:

      :erpc.call(node, Phantom.History, :list, [[method: "tools/call"]])

  Phantom doesn't record calls itself yet: the history holds what your
  application gives `record/1`. Entries are stored as they are, so leave out or
  mask sensitive values first.
  """

  alias Phantom.History.Store

  @doc false
  def child_spec(config) do
    {store, opts} = Keyword.pop(config, :store, Phantom.History.ETSStore)

    opts
    |> Keyword.put(:name, __MODULE__)
    |> store.child_spec()
    |> Supervisor.child_spec(id: __MODULE__)
  end

  @doc """
  Record an entry, dropping the oldest past the bound.

      Phantom.History.record(%{
        at: System.system_time(:microsecond),
        method: "tools/call",
        name: "greet",
        session_id: session.id,
        duration_ms: 12
      })
  """
  def record(entry), do: store().record(__MODULE__, entry)

  @doc """
  The entries that match every filter, newest first.

  Filters:

    * `:method` - the MCP method, such as `"tools/call"`.
    * `:name` - what was called, such as a tool's name.
    * `:session_id` - the session that called it.
    * `:since` - at this time or later, in microseconds of system time.
    * `:until` - before this time, in microseconds of system time.
  """
  def list(filters \\ []), do: store().list(__MODULE__, filters)

  @doc """
  How many entries match every filter, by method and name.

  Takes the filters of `list/1`.

      iex> Phantom.History.counts(session_id: "s1")
      %{{"tools/call", "greet"} => 3, {"ping", nil} => 1}
  """
  def counts(filters \\ []), do: store().counts(__MODULE__, filters)

  @doc "Drop all but the newest `keep` entries. `trim(0)` clears the history."
  def trim(keep), do: store().trim(__MODULE__, keep)

  @typedoc "See `t:Phantom.History.Store.entry/0`."
  @type entry :: Store.entry()

  defp store do
    :phantom_mcp
    |> Application.get_env(:history, [])
    |> Keyword.get(:store, Phantom.History.ETSStore)
  end
end
