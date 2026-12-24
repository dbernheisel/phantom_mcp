defmodule Phantom.Dashboard.Application do
  @moduledoc false
  use Application

  alias Phantom.Dashboard.History

  @impl Application
  def start(_type, _args) do
    config = Application.get_env(:phantom_mcp_dashboard, :history, [])
    recorder = if config[:capture], do: [History.Recorder], else: []

    Supervisor.start_link([{History, config} | recorder],
      strategy: :one_for_one,
      name: Phantom.Dashboard.Supervisor
    )
  end

  # The recorder detaches capture itself, unless it's killed because its store hangs.
  @impl Application
  def stop(_state), do: History.Capture.detach()
end
