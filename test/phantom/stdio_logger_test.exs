defmodule Phantom.StdioLoggerTest do
  # In a VM of its own, since it's about the VM's logger and stdout.
  use ExUnit.Case, async: true

  defmodule Script do
    def source(log) do
      """
      defmodule StdioLoggerRouter do
        use Phantom.Router, name: "Logs", vsn: "1.0"
      end

      require Logger
      # Tidewave, a test dependency, looks for a project as it starts.
      Application.put_env(:tidewave, :project_name, "stdio_logger")
      Application.ensure_all_started(:mix)
      {:ok, input} = StringIO.open("")
      {:ok, output} = StringIO.open("")
      opts = [router: StdioLoggerRouter, input: input, output: output, log: #{inspect(log)}]
      # It stops when its input ends, which is at once.
      Process.flag(:trap_exit, true)
      {:ok, _} = Phantom.Stdio.start_link(opts)
      Logger.error("from elixir")
      :logger.error("from erlang")
      :logger.error("from otp", %{domain: [:otp]})
      Logger.flush()
      :logger_std_h.filesync(:default)
      """
    end
  end

  test "logs go to stderr when the handler before wrote to a file" do
    path = Path.join(System.tmp_dir!(), "stdio_#{System.unique_integer([:positive])}.log")
    on_exit(fn -> File.rm(path) end)

    before = """
    {:ok, config} = :logger.get_handler_config(:default)
    :logger.remove_handler(:default)
    file = %{type: {:file, ~c"#{path}"}}
    :ok = :logger.add_handler(:default, :logger_std_h, %{config | config: file})
    """

    {stdout, stderr} = run(:stderr, before)
    assert stdout == ""
    assert stderr =~ "from elixir"
  end

  defp run(log, before \\ "") do
    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])
    err = Path.join(System.tmp_dir!(), "stdio_logger_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(err) end)

    args =
      ["-c", ~s(exec elixir "$@" 2> "#{err}"), "sh"] ++
        paths ++ ["-e", before <> Script.source(log)]

    {stdout, status} = System.cmd("sh", args)
    stderr = File.read!(err)
    assert status == 0, stderr
    {stdout, stderr}
  end

  test "logs go to stderr, and nothing goes to stdout" do
    {stdout, stderr} = run(:stderr)
    assert stdout == ""
    for source <- ~w[elixir erlang otp], do: assert(stderr =~ "from #{source}")
  end

  test "logs go to a file" do
    path = Path.join(System.tmp_dir!(), "stdio_#{System.unique_integer([:positive])}.log")
    on_exit(fn -> File.rm(path) end)
    {stdout, _stderr} = run(path)
    assert stdout == ""
    assert File.read!(path) =~ "from elixir"
  end
end
