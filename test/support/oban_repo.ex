defmodule Phantom.Test.ObanRepo do
  @moduledoc """
  A SQLite repo with Oban's tables, for the tests of `runtime_oban`.
  """

  use Ecto.Repo, otp_app: :phantom_mcp, adapter: Ecto.Adapters.SQLite3

  defmodule Migration do
    @moduledoc false
    use Ecto.Migration

    def up, do: Oban.Migration.up()
  end

  def migrate!, do: Ecto.Migrator.up(__MODULE__, 1, Migration, log: false)

  @doc """
  Starts the repo and an Oban instance over it on this node, held by a process
  of their own rather than the caller. Stop them with `stop_held/1`.
  """
  def start_held(repo_opts, oban_opts) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        {:ok, repo} = start_link(repo_opts)
        {:ok, oban} = Oban.start_link(oban_opts)
        send(parent, {:started, self()})
        receive do: (:stop -> :ok)
        Supervisor.stop(oban)
        Supervisor.stop(repo)
      end)

    receive do
      {:started, ^pid} ->
        Process.demonitor(monitor, [:flush])
        pid

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        exit(reason)
    end
  end

  @doc "Returns once both have stopped, so their names are free."
  def stop_held(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    receive do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> :ok)
  end
end
