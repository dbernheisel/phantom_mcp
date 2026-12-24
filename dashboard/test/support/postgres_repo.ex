defmodule Phantom.DashboardTest.PostgresRepo do
  # Stands in for a repo of a server the suite doesn't have: `answer` is what
  # the database returns for its SQL. The statistics library is the real one.
  use Agent

  def start_link(answer), do: Agent.start_link(fn -> answer end, name: __MODULE__)
  def __adapter__, do: Ecto.Adapters.Postgres
  def checkout(fun, _opts), do: fun.()
  def query!(sql, [], _opts), do: Agent.get(__MODULE__, & &1).(sql)
end
