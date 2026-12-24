defmodule Phantom.Dashboard.HostedRouter do
  @moduledoc false
  # Stands in for the host's router in the socket of a page made for
  # LiveDashboard. PageBuilder builds each link from the LiveDashboard prefix of
  # the socket's router, and the host's has none, or that of LiveDashboard
  # itself. PageBuilder asks for it without arguments, so the page's process
  # keeps it.

  def put(socket, prefix) do
    Process.put(__MODULE__, {socket.router, prefix})
    %{socket | router: __MODULE__}
  end

  def __live_dashboard_prefix__ do
    {_router, prefix} = Process.get(__MODULE__)
    prefix
  end

  # LiveView looks up where a patch goes with this.
  def __match_route__(method, path, host) do
    {router, _prefix} = Process.get(__MODULE__)
    router.__match_route__(method, path, host)
  end
end
