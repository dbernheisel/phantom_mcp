# LiveDashboard writes JSON with Phoenix's library, which is Jason unless set.
Application.put_env(:phoenix, :json_library, JSON)

# epmd only starts on its own when the VM boots with --name or --sname.
with {:error, _} <- :erl_epmd.names(), do: {_, 0} = System.cmd("epmd", ["-daemon"])
{:ok, _} = Node.start(:"dashboard@127.0.0.1")

# What Phantom shares between nodes started under the name the node had before.
Logger.configure(level: :none)
for app <- [:phantom_mcp_dashboard, :phantom_mcp], do: :ok = Application.stop(app)
{:ok, _} = Application.ensure_all_started(:phantom_mcp_dashboard)
Logger.configure(level: :warning)

alias Phantom.DashboardTest.{Endpoint, PrefixedEndpoint}

config = [
  secret_key_base: String.duplicate("dashboard", 8),
  live_view: [signing_salt: "dashboard"],
  pubsub_server: Phantom.DashboardTest.PubSub,
  render_errors: [formats: [html: Phantom.DashboardTest.ErrorHTML]]
]

Application.put_env(:phantom_mcp_dashboard, Endpoint, config)
Application.put_env(:phantom_mcp_dashboard, PrefixedEndpoint, [url: [path: "/app"]] ++ config)

Application.put_env(:ecto_sqlite3, :json_library, JSON)

# Tests that need Oban Met start it.
Application.put_env(:oban_met, :auto_start, false)

{:ok, _} =
  Supervisor.start_link([{Phoenix.PubSub, name: Phantom.DashboardTest.PubSub}],
    strategy: :one_for_one
  )

{:ok, _} = Endpoint.start_link()
{:ok, _} = PrefixedEndpoint.start_link()
ExUnit.start()
