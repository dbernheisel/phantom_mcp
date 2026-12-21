defmodule Phantom.Tools.RuntimeErrorsTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.ErrorBuffer

  require Logger

  @moduletag :capture_log

  # The handler that listens while no buffer is running.
  @window_handler Phantom.Tools.Runtime.ErrorBuffer.Window

  # The why of an error logged without a crash.
  @logged "logged (message not kept)"

  defmodule Router do
    use Phantom.Router, name: "RuntimeErrors", vsn: "1.0"

    mount_runtime_tools only: [runtime_errors: [buffer: Phantom.Tools.RuntimeErrorsTest.Buffer]]
  end

  defmodule Crasher do
    use GenServer

    def init(secret), do: {:ok, secret}
    def handle_call(:boom, _from, _secret), do: raise(ArgumentError, "boom")
  end

  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    {:ok, session: build_session(Router)}
  end

  defp errors(args, session, opts) do
    {:reply, %{structuredContent: content}, _session} =
      Runtime.runtime_errors(args, session, opts)

    content
  end

  defp crash(name, secret) do
    {:ok, pid} = GenServer.start(Crasher, secret, name: name)
    ref = Process.monitor(pid)
    catch_exit(GenServer.call(pid, :boom))
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
  end

  describe "with a buffer" do
    test "groups crashes by who and why, with the stack and without the state",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})
      secret = "s3cr3t-#{test}"

      name = :"#{test} crasher"
      crash(name, secret)
      crash(name, secret)

      result = errors(%{}, session, buffer: test)
      assert [row] = Enum.filter(result.rows, &(&1.who == inspect(name)))

      assert %{count: 2, node: node, why: why, where: where, stacktrace: [_ | _] = stack} = row
      assert node == to_string(node())
      assert why =~ "ArgumentError"
      assert why =~ "boom"
      assert where =~ "Crasher.handle_call/3"
      assert Enum.any?(stack, &(&1 =~ "Crasher.handle_call/3"))
      assert {:ok, _, _} = DateTime.from_iso8601(row.first_at)
      assert {:ok, _, _} = DateTime.from_iso8601(row.last_at)

      refute JSON.encode!(result) =~ secret
    end

    test "groups a task's crash by its function", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})
      supervisor = start_supervised!(Task.Supervisor)

      {:ok, pid} =
        Task.Supervisor.start_child(supervisor, fn -> :ok = Enum.random([test]) end)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

      result = errors(%{}, session, buffer: test)
      assert [row] = Enum.filter(result.rows, &(&1.why =~ "MatchError" and &1.why =~ "#{test}"))
      assert row.who =~ "anonymous fn/0 in #{inspect(__MODULE__)}"
      assert row.count == 1
    end

    test "groups a logged error by where it was logged, without its message",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      for id <- [1, 22], do: Logger.error("failed for secret-id=#{id}")
      Logger.warning("only a warning")

      result = errors(%{}, session, buffer: test)
      assert [row] = Enum.filter(result.rows, &(&1.where =~ "by where it was logged"))
      assert %{count: 2, why: @logged, stacktrace: []} = row
      refute JSON.encode!(result) =~ "secret-id"
    end

    test "cuts a large term in a crash's reason", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})
      supervisor = start_supervised!(Task.Supervisor)
      large = List.duplicate(test, 10_000)

      for fun <- [fn -> :ok = Enum.random([large]) end, fn -> exit({:large, large}) end] do
        {:ok, pid} = Task.Supervisor.start_child(supervisor, fun)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      end

      result = errors(%{}, session, buffer: test)
      rows = Enum.filter(result.rows, &(&1.who =~ "cuts a large term"))
      assert [match, exit] = Enum.sort_by(rows, & &1.why)
      assert match.why =~ "MatchError"
      assert String.length(match.why) <= 501
      assert exit.why == "exit: :large"
      assert byte_size(JSON.encode!(rows)) < 5_000
    end

    test "keeps a fixed number of errors and says so", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test, max_errors: 2})

      for n <- 1..5, do: Logger.error("number #{n}")

      result = errors(%{}, session, buffer: test)
      assert Enum.any?(result.notes, &(&1 =~ "latest 2"))
      assert [%{count: count}] = Enum.filter(result.rows, &(&1.where =~ "keeps a fixed number"))
      assert count <= 2
    end

    test "cuts rows over the cap and says so", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      Logger.error("first")
      Logger.error("second, from another line")

      result = errors(%{"limit" => 1}, session, buffer: test)
      assert [_row] = result.rows
      assert result.truncated
      assert Enum.any?(result.notes, &(&1 =~ "Showing 1 of"))
    end

    test "removes its handler when it stops", %{test: test} do
      start_supervised!({ErrorBuffer, name: test})
      assert test in :logger.get_handler_ids()

      stop_supervised!(ErrorBuffer)
      refute test in :logger.get_handler_ids()
    end

    test "is found through the router's option", %{session: session} do
      start_supervised!({ErrorBuffer, name: Phantom.Tools.RuntimeErrorsTest.Buffer})
      Logger.error("through the router")

      assert %{structuredContent: %{rows: rows}} = call_tool(session, :runtime_errors, %{})
      assert Enum.any?(rows, &(&1.where =~ "is found through the router"))
    end
  end

  describe "without a buffer" do
    test "listens for window_ms, then removes its handler", %{session: session} do
      parent = self()

      spawn_link(fn ->
        await_handler()
        Logger.error("while listening")
        send(parent, :logged)
      end)

      result = errors(%{"window_ms" => 1_000}, session, buffer: :no_buffer)
      assert_received :logged
      assert Enum.any?(result.rows, &(&1.where =~ "listens for window_ms"))
      assert Enum.any?(result.notes, &(&1 =~ "ErrorBuffer"))
      refute @window_handler in :logger.get_handler_ids()
    end

    test "listens once at a time", %{session: session} do
      first = Task.async(fn -> errors(%{"window_ms" => 300}, session, buffer: :no_buffer) end)
      await_handler()

      second = errors(%{"window_ms" => 1}, session, buffer: :no_buffer)
      assert Enum.any?(second.notes, &(&1 =~ "already listening"))

      Task.await(first)
      refute @window_handler in :logger.get_handler_ids()
    end

    test "a killed listener leaves no handler behind" do
      opts = %{
        buffer: :no_buffer,
        window_ms: 5_000,
        default_window_ms: 1_000,
        max_events: 10,
        order_by: :last_at,
        limit: 10
      }

      listener = spawn(fn -> Runtime.Collect.errors(opts) end)
      await_handler()

      buffer = Process.whereis(@window_handler)
      ref = Process.monitor(buffer)
      Process.exit(listener, :kill)

      assert_receive {:DOWN, ^ref, :process, ^buffer, _reason}, 5_000
      refute @window_handler in :logger.get_handler_ids()
    end

    test "window_ms is capped", %{session: session} do
      result = errors(%{"window_ms" => 60_000}, session, buffer: :no_buffer, max_window_ms: 10)
      assert "window_ms was cut to 10." in result.notes
    end
  end

  defp await_handler(tries \\ 200) do
    cond do
      @window_handler in :logger.get_handler_ids() -> :ok
      tries == 0 -> flunk("runtime_errors never started listening")
      true -> Process.sleep(5) && await_handler(tries - 1)
    end
  end
end
