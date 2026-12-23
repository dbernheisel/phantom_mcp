defmodule Phantom.Dashboard.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    Supervisor.start_link(
      [{Phantom.Dashboard.History, Application.get_env(:phantom_mcp_dashboard, :history, [])}],
      strategy: :one_for_one,
      name: Phantom.Dashboard.Supervisor
    )
  end
end
