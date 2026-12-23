# epmd only starts on its own when the VM boots with --name or --sname.
with {:error, _} <- :erl_epmd.names(), do: {_, 0} = System.cmd("epmd", ["-daemon"])
{:ok, _} = Node.start(:"dashboard@127.0.0.1")

Application.put_env(:phantom_mcp_dashboard, Phantom.DashboardTest.Endpoint,
  secret_key_base: String.duplicate("dashboard", 8),
  live_view: [signing_salt: "dashboard"],
  render_errors: [formats: [html: Phantom.DashboardTest.ErrorHTML]]
)

Logger.configure(level: :warning)
{:ok, _} = Phantom.DashboardTest.Endpoint.start_link()
ExUnit.start()
