defmodule Phantom.DashboardTest.AnalyticsRepo do
  # A second repo, for an application that runs more than one.
  use Ecto.Repo, otp_app: :phantom_mcp_dashboard, adapter: Ecto.Adapters.SQLite3

  # Runs it on another node, until that node stops.
  def start_on(node, database), do: :erpc.call(node, __MODULE__, :start_unlinked, [database])

  def start_unlinked(database) do
    Logger.configure(level: :warning)
    Application.put_env(:ecto_sqlite3, :json_library, JSON)
    {:ok, _} = Application.ensure_all_started(:ecto_sqlite3)
    {:ok, pid} = start_link(database: database, pool_size: 1, log: false)
    Process.unlink(pid)
    query!("CREATE TABLE elsewhere (id INTEGER PRIMARY KEY)")
    :ok
  end
end
