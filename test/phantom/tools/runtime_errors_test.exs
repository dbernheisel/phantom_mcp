defmodule Phantom.Tools.RuntimeErrorsTest do
  # Not async: these tests add and remove :logger handlers, and on OTP 27
  # :logger.get_handler_config/0 (called by capture_log's Logger.flush in other
  # async modules) raises when a handler goes away while it lists them.
  use ExUnit.Case, async: false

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

    def init(state), do: {:ok, state}
    def handle_call(:boom, _from, state), do: raise(ArgumentError, "boom #{state.token}")
    def handle_call(:missing_key, _from, state), do: {:reply, state.missing, state}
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

  defp crash(name, secret, request \\ :boom) do
    {:ok, pid} = GenServer.start(Crasher, %{token: secret}, name: name)
    ref = Process.monitor(pid)
    catch_exit(GenServer.call(pid, request))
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
      assert why == "ArgumentError"
      assert where =~ "Crasher.handle_call/3"
      assert Enum.any?(stack, &(&1 =~ "Crasher.handle_call/3"))
      assert {:ok, _, _} = DateTime.from_iso8601(row.first_at)
      assert {:ok, _, _} = DateTime.from_iso8601(row.last_at)

      refute JSON.encode!(result) =~ secret
    end

    test "keeps no term from an exception, such as a KeyError's map",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})
      secret = "SECRET-TOKEN-#{test}"

      name = :"#{test} crasher"
      crash(name, secret, :missing_key)

      result = errors(%{}, session, buffer: test)

      assert [%{why: "KeyError", where: where}] =
               Enum.filter(result.rows, &(&1.who == inspect(name)))

      assert where =~ "Crasher.handle_call/3"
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
      assert [row] = Enum.filter(result.rows, &(&1.who =~ "groups a task's crash"))
      assert row.who =~ "anonymous fn/0 in #{inspect(__MODULE__)}"
      assert row.why == "MatchError"
      assert row.count == 1
    end

    test "names a labeled process by its label, the latest of those that differ in an ID only",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      for id <- [41, "42"] do
        Task.await(
          Task.async(fn ->
            Process.set_label({test, id})
            Logger.error("failed")
          end)
        )
      end

      result = errors(%{}, session, buffer: test)
      assert [row] = Enum.filter(result.rows, &(&1.who =~ inspect(test)))
      assert %{count: 2, processes: 2} = row
      assert row.who == ~s({#{inspect(test)}, "42"})
    end

    test "masks the ID of a Phoenix socket that failed", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      Task.await(
        Task.async(fn ->
          Process.set_label({Phoenix.Socket, test, "users_sessions:SECRET"})
          Logger.error("failed")
        end)
      )

      result = errors(%{}, session, buffer: test)
      who = ~s({Phoenix.Socket, #{inspect(test)}, "users_sessions:*"})
      assert [_row] = Enum.filter(result.rows, &(&1.who == who))
      refute JSON.encode!(result) =~ "SECRET"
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

    test "keeps no large term from a crash's reason", %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})
      supervisor = start_supervised!(Task.Supervisor)
      large = List.duplicate(test, 10_000)

      for fun <- [fn -> :ok = Enum.random([large]) end, fn -> exit({:large, large}) end] do
        {:ok, pid} = Task.Supervisor.start_child(supervisor, fun)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      end

      result = errors(%{}, session, buffer: test)
      rows = Enum.filter(result.rows, &(&1.who =~ "keeps no large term"))
      assert ["MatchError", "exit: :large"] = rows |> Enum.map(& &1.why) |> Enum.sort()
      assert byte_size(JSON.encode!(rows)) < 5_000
    end

    test "keeps an OTP report's label, but not a label that carries a value",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      Logger.error(%{label: {:supervisor, :child_terminated}, report: %{}})
      Logger.error(%{label: {:payment_failed, "card-SECRET-4242"}, report: %{}})

      result = errors(%{}, session, buffer: test)
      rows = Enum.filter(result.rows, &(&1.where =~ "keeps an OTP report's label"))
      whys = rows |> Enum.map(& &1.why) |> Enum.sort()
      assert whys == [@logged, "report: {:supervisor, :child_terminated}"]
      refute JSON.encode!(result) =~ "SECRET"
    end

    test "doesn't name the logger as who failed for another process",
         %{session: session, test: test} do
      start_supervised!({ErrorBuffer, name: test})

      for _ <- 1..2 do
        {pid, ref} = spawn_monitor(fn -> raise RuntimeError, "#{test}" end)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
      end

      # :logger_proxy logs the crash after the process is down.
      rows =
        await_rows(fn ->
          errors(%{}, session, buffer: test).rows
          |> Enum.filter(&(&1.where =~ "doesn't name the logger"))
          |> Enum.filter(&(&1.count == 2))
        end)

      assert [%{who: nil, why: "RuntimeError", count: 2, processes: 2}] = rows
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

  defp await_rows(fun, tries \\ 200) do
    case fun.() do
      [] when tries > 0 -> Process.sleep(10) && await_rows(fun, tries - 1)
      rows -> rows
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
