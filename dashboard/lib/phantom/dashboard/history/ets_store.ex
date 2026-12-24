defmodule Phantom.Dashboard.History.ETSStore do
  @moduledoc """
  The default `Phantom.Dashboard.History.Store`. It keeps entries in an ETS table on each
  node, so they are lost when the node restarts.

      config :phantom_mcp_dashboard, :history, max_entries: 5_000

  ## Options

    * `:max_entries` - entries kept, and as many elicitations, tasks and rejections.
      Past it, the oldest are dropped. Default `1_000`.

  The store's process only owns the table. Recording and reading go straight to
  ETS:

  ```mermaid
  flowchart LR
    caller[Capture, or your code] -- record --> ets[(ETS)]
    reader[Reader] -- list, counts --> ets
    store[ETSStore process] -. owns .-> ets
  ```
  """

  @behaviour Phantom.Dashboard.History.Store

  use GenServer

  alias Phantom.Dashboard.History.Table

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, max_entries: Table.default_max_entries()])
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  @impl Phantom.Dashboard.History.Store
  defdelegate record(name, entry), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate list(name, filters), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate counts(name, filters), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate trim(name, keep), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate record_elicitation(name, elicitation), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate resolve_elicitation(name, id, resolution), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate elicitations(name), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate update_task(name, id, fun), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate tasks(name), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate record_rejection(name, rejection), to: Table

  @impl Phantom.Dashboard.History.Store
  defdelegate rejections(name), to: Table

  @impl GenServer
  def init(opts) do
    name = Table.create(opts[:name])
    :ok = Table.set_bound(name, opts[:max_entries])
    {:ok, nil}
  end
end
