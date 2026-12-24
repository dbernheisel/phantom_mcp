defmodule Phantom.DashboardTest.ObanNode do
  alias Phantom.DashboardTest.ObanMigration
  alias Phantom.DashboardTest.ObanRepo

  # Runs Oban on another node, on a database of its own with `jobs`, each a
  # queue and how many of its jobs are available. Stops with the node.
  def start(node, database, jobs) do
    pid = Node.spawn(node, __MODULE__, :run, [database, jobs, self()])
    monitor = Process.monitor(pid)

    receive do
      {^pid, :ready} -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, _, _, reason} -> raise "Oban didn't start: #{inspect(reason)}"
    end
  end

  def run(database, jobs, test) do
    Logger.configure(level: :warning)
    Application.put_env(:ecto_sqlite3, :json_library, JSON)
    {:ok, _} = Application.ensure_all_started([:ecto_sqlite3, :oban])
    {:ok, _} = ObanRepo.start_link(database: database, pool_size: 1, log: false)
    Ecto.Migrator.up(ObanRepo, 1, ObanMigration, log: false)
    {:ok, _} = Oban.start_link(repo: ObanRepo, engine: Oban.Engines.Lite, queues: [])
    for {queue, count} <- jobs, do: insert_jobs(queue, "available", count)

    send(test, {self(), :ready})
    Process.sleep(:infinity)
  end

  def insert_jobs(queue, state, count) do
    for _job <- 1..count do
      ObanRepo.insert!(%Oban.Job{worker: "MyApp.Worker", queue: queue, state: state, args: %{}})
    end
  end
end
