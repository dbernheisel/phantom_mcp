defmodule Phantom.DashboardTest.ObanMigration do
  use Ecto.Migration

  def up, do: Oban.Migration.up()
end
