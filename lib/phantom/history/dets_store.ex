defmodule Phantom.History.DETSStore do
  @moduledoc """
  A `Phantom.History.Store` that also writes entries to a DETS file, so they
  survive a restart.

      config :phantom_mcp, :history,
        store: Phantom.History.DETSStore,
        path: "/var/lib/my_app/history.dets",
        max_entries: 5_000

  ## Options

    * `:path` - the file. Required. Each node needs its own, including nodes on
      the same machine.
    * `:max_entries` - entries kept, in memory and in the file. Past it, the
      oldest are dropped from both. Default `1_000`.

  Entries are read from memory, never from the file, so the history takes as
  much memory as with `Phantom.History.ETSStore`. The store loads the file when
  it starts, and Phantom doesn't start when it can't open the file.

  DETS writes to disk a few seconds late, so a node that is killed can lose its
  latest entries, and it repairs the file the next time it opens it. Only the
  application's user can read the file.

  When DETS can't write, such as on a full disk,
  `c:Phantom.History.Store.record/2` returns an error and doesn't keep the
  entry, until the node restarts. Repairing the file needs free space too, and
  can lose entries. A DETS file can't pass 2 GB.

  ```mermaid
  flowchart LR
    call[Process handling a call] -- record, first --> dets[(DETS file)]
    call -- record, second --> ets[(ETS)]
    reader[Reader] -- list, counts --> ets
    store[DETSStore process] -. "owns; loads the file into ETS on start" .-> ets
  ```
  """

  @behaviour Phantom.History.Store

  use GenServer

  alias Phantom.History.Table

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, :path, max_entries: Table.default_max_entries()])
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  # The file comes first: whoever drops a row from ETS then finds it in the file.
  @impl Phantom.History.Store
  def record(name, entry) do
    row = Table.next_row(name, entry)

    with :ok <- :dets.insert(name, row) do
      Table.insert(name, row)
      delete_from_file(name, Table.drop_past_bound(name))
    end
  end

  @impl Phantom.History.Store
  defdelegate list(name, filters), to: Table

  @impl Phantom.History.Store
  defdelegate counts(name, filters), to: Table

  @impl Phantom.History.Store
  def trim(name, keep), do: delete_from_file(name, Table.keep_newest(name, keep))

  defp delete_from_file(name, seqs) do
    Enum.reduce(seqs, :ok, fn seq, result ->
      with :ok <- :dets.delete(name, seq), do: result
    end)
  end

  @impl GenServer
  def init(opts) do
    name = opts[:name]
    path = Keyword.fetch!(opts, :path)
    Process.flag(:trap_exit, true)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, ^name} <- :dets.open_file(name, file: String.to_charlist(path), type: :set),
         :ok <- File.chmod(path, 0o600),
         ^name <- name |> Table.create() |> then(&:dets.to_ets(name, &1)),
         :ok <- Table.set_bound(name, opts[:max_entries]),
         :ok <- delete_from_file(name, Table.drop_past_bound(name)) do
      {:ok, name}
    else
      {:error, reason} -> {:stop, {:history_file, path, reason}}
    end
  end

  @impl GenServer
  def terminate(_reason, name), do: :dets.close(name)
end
