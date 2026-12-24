defmodule Phantom.Dashboard.Application do
  @moduledoc false
  use Application

  alias Phantom.Dashboard.History

  @impl Application
  def start(_type, _args) do
    config = Application.get_env(:phantom_mcp_dashboard, :history, [])
    opts = [strategy: :one_for_one, name: Phantom.Dashboard.Supervisor]

    with {:ok, supervisor} <- Supervisor.start_link([{History, config}], opts) do
      if config[:capture], do: History.Capture.attach()
      {:ok, supervisor}
    end
  end

  @impl Application
  def stop(_state), do: History.Capture.detach()
end
