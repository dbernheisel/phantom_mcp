exclude = Keyword.get(ExUnit.configuration(), :exclude, [])

unless :clustered in exclude do
  # epmd only starts on its own when the VM boots with --name/--sname
  with {:error, _} <- :erl_epmd.names() do
    {_, 0} = System.cmd("epmd", ["-daemon"])
  end

  Phantom.Test.Cluster.spawn([
    {:"node1@127.0.0.1", port: 4101},
    {:"node2@127.0.0.1", port: 4102}
  ])
end

ExUnit.start(exclude: [:conformance, :acts | exclude])

# On OTP 27, :logger.get_handler_config/0 (called by Logger.flush/0, so by every
# capture_log/1) raises when a handler is removed while it lists them. ExUnit
# adds its capture handler with the first capture and removes it with the last,
# so concurrent async tests race. Keep one capture open for the whole run so
# that handler is never removed.
if String.to_integer(System.otp_release()) < 28 do
  {:ok, keeper} = StringIO.open("")
  ExUnit.CaptureServer.log_capture_on(self(), keeper, level: :emergency)
end
