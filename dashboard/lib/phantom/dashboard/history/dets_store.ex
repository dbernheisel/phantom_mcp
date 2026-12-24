defmodule Phantom.Dashboard.History.DETSStore do
  @moduledoc """
  A `Phantom.Dashboard.History.Store` that also writes entries to a DETS file, so they
  survive a restart.

      config :phantom_mcp_dashboard, :history,
        store: Phantom.Dashboard.History.DETSStore,
        path: "/var/lib/my_app/history.dets",
        max_entries: 5_000

  ## Options

    * `:path` - the file. Required. Each node needs its own, including nodes on
      the same machine.
    * `:max_entries` - entries kept, in memory and in the file, and as many
      elicitations, tasks and rejections. Past it, the oldest are dropped from both.
      Default `1_000`.

  Entries are recorded and read in memory, as with `Phantom.Dashboard.History.ETSStore`,
  so a slow disk never holds up recording. Every few seconds, and when it stops,
  the store's process saves the changes to the file. A node that is killed loses
  what it hasn't saved yet, and repairs the file the next time it opens it.

  The store loads the file when it starts. When it can't open the file, the
  `phantom_mcp_dashboard` application doesn't start, which stops a release from
  booting. When it can't save, such as on a full disk, it logs an
  error and keeps entries only in memory until the node restarts. Repairing the
  file needs free space too, and can lose entries. A DETS file can't pass 2 GB.

  ```mermaid
  flowchart LR
    caller[Capture, or your code] -- record --> ets[(ETS)]
    reader[Reader] -- list, counts --> ets
    ets -- save every few seconds --> dets[(DETS file)]
    dets -- load on start --> ets
  ```

  ## Who can read the file

  The file can hold the arguments of calls, so keep it in a folder that only the
  application's user can enter. When the folder doesn't exist, the store creates
  it that way, with mode `0700`.

  The store never changes a folder that exists, and logs a warning when it starts
  if its mode gives other users access. It doesn't check access control lists.
  The file itself is set to `0600` once it's open, but in such a folder others may
  read it for a moment when it's created, and its temporary copies while it's
  repaired, which happens when a node was killed during a save.
  """

  @behaviour Phantom.Dashboard.History.Store

  use GenServer

  require Logger

  alias Phantom.Dashboard.History.Table

  @save_interval to_timeout(second: 5)

  @doc false
  def start_link(opts) do
    opts = Keyword.validate!(opts, [:name, :path, max_entries: Table.default_max_entries()])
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
    name = opts[:name]
    path = Keyword.fetch!(opts, :path)

    with {:ok, path} <- Phantom.Utils.create_private_folder(path),
         Process.flag(:trap_exit, true),
         {:ok, ^name} <- :dets.open_file(name, file: String.to_charlist(path), type: :set),
         :ok <- File.chmod(path, 0o600),
         ^name <- name |> Table.create() |> then(&:dets.to_ets(name, &1)) do
      saved = Table.versions(name)
      :ok = Table.set_bound(name, opts[:max_entries])
      schedule_save()
      {:ok, %{name: name, path: path, saved: saved}}
    else
      {:error, reason} -> {:stop, {:history_file, path, reason}}
    end
  end

  @impl GenServer
  def handle_info(:save, %{name: name} = state) do
    case save(state) do
      {:ok, state} ->
        schedule_save()
        {:noreply, state}

      {:error, reason} ->
        log_failure(state, reason)
        :dets.close(name)
        {:noreply, %{state | saved: :failed}}
    end
  end

  @impl GenServer
  def terminate(_reason, %{saved: :failed}), do: :ok

  def terminate(_reason, %{name: name} = state) do
    with {:error, reason} <- save(state), do: log_failure(state, reason)
    :dets.close(name)
  end

  defp log_failure(%{path: path}, reason) do
    Logger.error(
      "Phantom.Dashboard.History can't save to #{path}, and keeps entries only in memory " <>
        "until it restarts: #{inspect(reason)}"
    )
  end

  defp schedule_save, do: Process.send_after(self(), :save, @save_interval)

  # Makes the file match ETS. Dropped rows go first, so the file never holds
  # more than ETS does. So does the old version of a row that changed.
  defp save(%{name: name, saved: saved} = state) do
    rows = Table.versions(name)

    if MapSet.equal?(rows, saved) do
      {:ok, state}
    else
      with :ok <- each_ok(MapSet.difference(saved, rows), &:dets.delete(name, &1)),
           :ok <- each_ok(MapSet.difference(rows, saved), &save_row(name, &1)),
           :ok <- :dets.sync(name) do
        {:ok, %{state | saved: rows}}
      end
    end
  end

  # A row that was dropped since `save/1` listed it isn't there to insert.
  defp save_row(name, key), do: :dets.insert(name, :ets.lookup(name, key))

  defp each_ok(rows, fun) do
    Enum.find_value(rows, :ok, fn {key, _version} ->
      with :ok <- fun.(key), do: nil
    end)
  end
end
