# epmd only starts on its own when the VM boots with --name or --sname.
with {:error, _} <- :erl_epmd.names(), do: {_, 0} = System.cmd("epmd", ["-daemon"])
{:ok, _} = Node.start(:"dashboard@127.0.0.1")

alias Phantom.DashboardTest.{Endpoint, PrefixedEndpoint}

config = [
  secret_key_base: String.duplicate("dashboard", 8),
  live_view: [signing_salt: "dashboard"],
  render_errors: [formats: [html: Phantom.DashboardTest.ErrorHTML]]
]

Application.put_env(:phantom_mcp_dashboard, Endpoint, config)
Application.put_env(:phantom_mcp_dashboard, PrefixedEndpoint, [url: [path: "/app"]] ++ config)

Logger.configure(level: :warning)
{:ok, _} = Endpoint.start_link()
{:ok, _} = PrefixedEndpoint.start_link()
ExUnit.start()
