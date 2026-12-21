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

  @doc "Starts the repo and an Oban instance over it, linked to a process that never ends."
  def start_unlinked(repo_opts, oban_opts) do
    parent = self()

    spawn(fn ->
      {:ok, _} = start_link(repo_opts)
      {:ok, _} = Oban.start_link(oban_opts)
      send(parent, {:started, self()})
      receive do: (:stop -> :ok)
    end)

    receive do: ({:started, pid} -> pid)
  end
end
