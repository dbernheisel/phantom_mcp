defmodule Phantom.History.ETSStore do
  @moduledoc """
  The default `Phantom.History.Store`. It keeps entries in an ETS table on each
  node, so they are lost when the node restarts.

      config :phantom_mcp, :history, max_entries: 5_000

  ## Options

    * `:max_entries` - entries kept. Past it, the oldest are dropped. Default
      `1_000`.

  The store's process only owns the table. Recording and reading go straight to
  ETS:

  ```mermaid
  flowchart LR
    call[Process handling a call] -- record --> ets[(ETS)]
    reader[Reader] -- list, counts --> ets
    store[ETSStore process] -. owns .-> ets
  ```
  """

  @behaviour Phantom.History.Store

  use GenServer

  alias Phantom.History.Table

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, max_entries: Table.default_max_entries()])
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @impl Phantom.History.Store
  def record(name, entry) do
    Table.insert(name, Table.next_row(name, entry))
    Table.drop_past_bound(name)
    :ok
  end

  @impl Phantom.History.Store
  defdelegate list(name, filters), to: Table

  @impl Phantom.History.Store
  defdelegate counts(name, filters), to: Table

  @impl Phantom.History.Store
  def trim(name, keep) do
    Table.keep_newest(name, keep)
    :ok
  end

  @impl GenServer
  def init(opts) do
    name = Table.create(opts[:name])
    :ok = Table.set_bound(name, opts[:max_entries])
    {:ok, nil}
  end
end
