defmodule Phantom.Tools.RuntimeTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime

  @runtime_tools ~w[runtime_memory runtime_processes runtime_process runtime_ets
                    runtime_ports runtime_supervisors runtime_trace runtime_eval]a

  defmodule Router do
    use Phantom.Router, name: "Runtime", vsn: "1.0"

    tool :runtime_memory, Phantom.Tools.Runtime
    tool :runtime_processes, Phantom.Tools.Runtime
    tool :runtime_process, Phantom.Tools.Runtime
    tool :runtime_ets, Phantom.Tools.Runtime
    tool :runtime_ports, Phantom.Tools.Runtime
    tool :runtime_supervisors, Phantom.Tools.Runtime
    tool :runtime_trace, Phantom.Tools.Runtime
    tool :runtime_eval, Phantom.Tools.Runtime
  end

  defmodule Capped do
    defdelegate __phantom_tool__(function), to: Phantom.Tools.Runtime

    def runtime_processes(args, session),
      do: Runtime.runtime_processes(args, session, max_rows: 2)

    def runtime_ets(args, session), do: Runtime.runtime_ets(args, session, max_bytes: 400)
    def runtime_trace(args, session), do: Runtime.runtime_trace(args, session, max_events: 5)
    def runtime_eval(args, session), do: Runtime.runtime_eval(args, session, timeout: 100)
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeCapped", vsn: "1.0"

    tool :runtime_processes, Phantom.Tools.RuntimeTest.Capped
    tool :runtime_ets, Phantom.Tools.RuntimeTest.Capped
    tool :runtime_trace, Phantom.Tools.RuntimeTest.Capped
    tool :runtime_eval, Phantom.Tools.RuntimeTest.Capped
  end

  defmodule Holder do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}
  end

  defmodule Traced do
    def work(n), do: n + 1
  end

  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: CappedRouter)
    {:ok, session: build_session(Router), capped: build_session(CappedRouter)}
  end

  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  defp local, do: to_string(node())

  # A process holding a secret in its state and its dictionary.
  defp secret_holder(secret, name) do
    pid =
      spawn_link(fn ->
        Process.register(self(), name)
        Process.put(:secret, secret)
        receive do: (:never -> secret)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  describe "declarations" do
    test "a bare declaration lists with a description and input schema" do
      tools = Router.__phantom__(:info).tools

      for name <- @runtime_tools do
        tool = Enum.find(tools, &(&1.name == to_string(name)))

        assert is_binary(tool.description) and tool.description != "",
               "#{name} has no description"

        assert %Phantom.Tool.JSONSchema{} = tool.input_schema
        assert %Phantom.Tool.JSONSchema{} = tool.output_schema
      end
    end

    test "read-only tools say so; runtime_eval doesn't" do
      tools = Map.new(Router.__phantom__(:info).tools, &{&1.name, &1})

      for name <- @runtime_tools -- [:runtime_eval] do
        assert tools[to_string(name)].annotations.read_only_hint == true
      end

      assert tools["runtime_eval"].annotations.read_only_hint == false
    end
  end

  describe "runtime_memory" do
    test "reports memory, counts and limits for this node", %{session: session} do
      assert %{rows: [row], truncated: false, errors: []} =
               session |> call_tool(:runtime_memory) |> structured()

      assert row.node == local()
      assert row.memory.total > 0
      assert row.process_count > 0 and row.process_limit >= row.process_count
      assert row.atom_count > 0 and row.ets_limit > 0
      assert row.allocated_bytes >= row.allocator_used_bytes
      assert is_integer(row.run_queue) and row.uptime_ms > 0
    end

    test "with window_ms, reports the change over the window", %{session: session} do
      assert %{rows: [%{delta: delta}]} =
               session |> call_tool(:runtime_memory, %{window_ms: 50}) |> structured()

      assert is_integer(delta.memory.total)
      assert is_integer(delta.process_count)
    end
  end

  describe "runtime_processes" do
    test "ranks and filters processes", %{session: session, test: test} do
      name = :"#{test}"

      pid =
        spawn_link(fn ->
          Process.register(self(), name)
          receive do: (:never -> :ok)
        end)

      for n <- 1..10, do: send(pid, {:msg, n})

      assert %{rows: [row]} =
               session
               |> call_tool(:runtime_processes, %{
                 registered_name: inspect(name),
                 order_by: "message_queue_len"
               })
               |> structured()

      assert row.pid == inspect(pid)
      assert row.registered_name == inspect(name)
      assert row.message_queue_len == 10
      assert row.node == local()
    end

    test "groups by initial call with counts and sums", %{session: session} do
      assert %{rows: [%{key: key, count: count, memory: memory} | _]} =
               session
               |> call_tool(:runtime_processes, %{group_by: "initial_call", limit: 5})
               |> structured()

      assert is_binary(key) and count > 0 and memory > 0
    end

    test "with window_ms, ranks by the change over the window", %{session: session, test: test} do
      name = :"#{test}"
      busy = spawn_link(fn -> spin(name) end)
      on_exit(fn -> Process.exit(busy, :kill) end)

      assert %{rows: [row]} =
               session
               |> call_tool(:runtime_processes, %{
                 registered_name: inspect(name),
                 order_by: "reductions",
                 window_ms: 50
               })
               |> structured()

      assert row.reductions_delta > 0
    end

    test "cuts rows over the cap and says so", %{capped: capped} do
      assert %{rows: rows, truncated: true, notes: [_ | _]} =
               capped |> call_tool(:runtime_processes) |> structured()

      assert length(rows) == 2
    end
  end

  describe "runtime_process" do
    test "describes one process by pid without its state", %{session: session} do
      secret = "s3cr3t-#{System.unique_integer([:positive])}"
      pid = start_supervised!({Holder, %{secret: secret}})

      result = call_tool(session, :runtime_process, %{process: inspect(pid)})
      refute JSON.encode!(result) =~ secret

      assert %{rows: [row]} = structured(result)
      assert row.pid == inspect(pid)
      assert row.initial_call == "Phantom.Tools.RuntimeTest.Holder.init/1"
      assert [_ | _] = row.ancestors
      assert Enum.all?(row.current_stacktrace, &is_binary/1)
    end

    test "finds a process by registered name", %{session: session} do
      assert %{rows: [%{registered_name: ":logger"}]} =
               session |> call_tool(:runtime_process, %{process: ":logger"}) |> structured()
    end

    test "an unknown process is a tool error", %{session: session} do
      session
      |> call_tool(:runtime_process, %{process: "NoSuch.Process"})
      |> assert_tool_error(~r/no process/i)
    end
  end

  describe "runtime_ets" do
    test "lists tables without their contents", %{session: session, test: test} do
      secret = "s3cr3t-#{System.unique_integer([:positive])}"
      table = :ets.new(:"#{test}", [:named_table, :public])
      :ets.insert(table, {:key, secret})

      result = call_tool(session, :runtime_ets, %{name: inspect(table)})
      refute JSON.encode!(result) =~ secret

      assert %{rows: [row]} = structured(result)
      assert row.name == inspect(table)
      assert row.size == 1 and row.memory > 0
      assert row.owner == inspect(self())
      assert row.protection == "public"
    end

    test "with window_ms, reports size and memory deltas", %{session: session, test: test} do
      table = :ets.new(:"#{test}", [:named_table, :public])

      filler = spawn_link(fn -> fill(table, 1) end)

      on_exit(fn -> Process.exit(filler, :kill) end)

      assert %{rows: [row]} =
               session
               |> call_tool(:runtime_ets, %{name: inspect(table), window_ms: 100})
               |> structured()

      assert row.size_delta > 0
      assert row.memory_delta > 0
    end

    test "cuts rows over the byte cap and says so", %{capped: capped} do
      assert %{truncated: true, notes: [_ | _], rows: rows} =
               capped |> call_tool(:runtime_ets) |> structured()

      assert byte_size(JSON.encode!(rows)) <= 400
    end
  end

  describe "runtime_ports" do
    test "lists sockets with their addresses", %{session: session} do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)

      assert %{rows: rows} =
               session |> call_tool(:runtime_ports, %{limit: 1000}) |> structured()

      assert Enum.any?(rows, &(&1.local_address == "127.0.0.1:#{port}"))
    end
  end

  describe "runtime_supervisors" do
    test "walks an application's supervision tree", %{session: session} do
      assert %{rows: [_ | _] = rows} =
               session
               |> call_tool(:runtime_supervisors, %{application: "phantom_mcp"})
               |> structured()

      assert Enum.all?(rows, &(&1.application == "phantom_mcp"))
      assert Enum.any?(rows, &(&1.depth == 0 and &1.type in ["worker", "supervisor"]))
    end
  end

  describe "nodes" do
    test "a node that isn't connected is a per-node error", %{session: session} do
      assert %{rows: [], errors: [%{node: "nope@nowhere", error: error}]} =
               session
               |> call_tool(:runtime_memory, %{nodes: ["nope@nowhere"]})
               |> structured()

      assert error =~ "not connected"
    end
  end

  describe "secrets" do
    test "no read-only tool shows process state, dictionaries or table contents",
         %{session: session, test: test} do
      secret = "s3cr3t-#{System.unique_integer([:positive])}"
      name = :"#{test}"
      pid = secret_holder(secret, name)
      table = :ets.new(:"#{test} table", [:public])
      :ets.insert(table, {secret, secret})

      calls = [
        {:runtime_memory, %{}},
        {:runtime_processes, %{registered_name: inspect(name)}},
        {:runtime_processes, %{group_by: "registered_name", registered_name: inspect(name)}},
        {:runtime_process, %{process: inspect(pid)}},
        {:runtime_ets, %{limit: 1000}},
        {:runtime_ports, %{limit: 1000}},
        {:runtime_supervisors, %{}}
      ]

      for {tool, args} <- calls do
        refute JSON.encode!(call_tool(session, tool, args)) =~ secret, "#{tool} leaked"
      end
    end
  end

  describe "runtime_trace" do
    test "messages_to counts who sends to a process and the kind of message",
         %{session: session, test: test} do
      target = spawn_link(fn -> sink() end)
      sender = spawn_link(fn -> send_every(target, {:"#{test}", "s3cr3t"}, 5) end)
      on_exit(fn -> Process.exit(sender, :kill) end)

      result =
        call_tool(session, :runtime_trace, %{
          mode: "messages_to",
          process: inspect(target),
          window_ms: 100
        })

      refute JSON.encode!(result) =~ "s3cr3t"

      assert %{rows: rows} = structured(result)
      assert %{count: count} = Enum.find(rows, &(&1.sender == inspect(sender)))
      assert count > 0
      assert Enum.all?(rows, &(&1.kind == inspect(:"#{test}")))
    end

    test "calls reports calls and time per function", %{session: session} do
      worker = spawn_link(fn -> call_every(5) end)
      on_exit(fn -> Process.exit(worker, :kill) end)

      assert %{rows: rows} =
               session
               |> call_tool(:runtime_trace, %{
                 mode: "calls",
                 module: inspect(Traced),
                 window_ms: 100
               })
               |> structured()

      assert %{calls: calls, time_us: time} =
               Enum.find(rows, &(&1.function == "Phantom.Tools.RuntimeTest.Traced.work/1"))

      assert calls > 0 and time >= 0
    end

    test "exits reports what a process starts and how it exits", %{session: session} do
      target =
        spawn(fn ->
          receive do
            :go ->
              spawn(fn -> :ok end)
              exit(:boom)
          end
        end)

      spawn(fn ->
        Process.sleep(20)
        send(target, :go)
      end)

      assert %{rows: rows} =
               session
               |> call_tool(:runtime_trace, %{
                 mode: "exits",
                 process: inspect(target),
                 window_ms: 200
               })
               |> structured()

      assert Enum.any?(rows, &(&1.event == "spawn"))
      assert Enum.any?(rows, &(&1.event == "exit" and &1.detail == "boom"))
    end

    test "stops at its event cap and says so", %{capped: capped} do
      target = spawn_link(fn -> sink() end)
      sender = spawn_link(fn -> send_every(target, :ping, 1) end)
      on_exit(fn -> Process.exit(sender, :kill) end)

      assert %{truncated: true, notes: [_ | _], rows: [%{count: count}]} =
               capped
               |> call_tool(:runtime_trace, %{
                 mode: "messages_to",
                 process: inspect(target),
                 window_ms: 1_000
               })
               |> structured()

      assert count <= 5
      refute_session()
    end

    test "runs one trace at a time and leaves no session behind", %{session: session} do
      target = spawn_link(fn -> sink() end)
      args = %{mode: "messages_to", process: inspect(target), window_ms: 300}

      first = Task.async(fn -> call_tool(session, :runtime_trace, args) end)
      await_session()

      session
      |> call_tool(:runtime_trace, args)
      |> assert_tool_error(~r/already running/)

      assert %{rows: []} = first |> Task.await() |> structured()
      refute_session()
    end

    test "a killed caller leaves no session behind", %{session: session} do
      target = spawn_link(fn -> sink() end)
      args = %{"mode" => "messages_to", "process" => inspect(target), "window_ms" => 5_000}

      caller = spawn(fn -> Runtime.runtime_trace(args, session) end)
      await_session()
      Process.exit(caller, :kill)

      refute_session()
    end
  end

  describe "runtime_eval" do
    test "returns the result and captured output", %{session: session} do
      assert %{result: ":done", output: "hello\n"} =
               session
               |> call_tool(:runtime_eval, %{code: ~s|IO.puts("hello"); :done|})
               |> structured()
    end

    test "a raise is a tool error", %{session: session} do
      session
      |> call_tool(:runtime_eval, %{code: ~s|raise "nope"|})
      |> assert_tool_error(~r/RuntimeError.*nope/s)
    end

    test "a timeout is a tool error and kills the evaluation", %{capped: capped, test: test} do
      name = :"#{test}"

      capped
      |> call_tool(:runtime_eval, %{
        code: "Process.register(self(), #{inspect(name)}); Process.sleep(:infinity)"
      })
      |> assert_tool_error(~r/timed out/)

      refute Process.whereis(name)
    end
  end

  defp sink do
    receive do
      _ -> sink()
    end
  end

  defp send_every(target, message, ms) do
    send(target, message)
    Process.sleep(ms)
    send_every(target, message, ms)
  end

  defp call_every(ms) do
    Traced.work(1)
    Process.sleep(ms)
    call_every(ms)
  end

  # Grows the table for as long as the test runs.
  defp fill(table, n) do
    :ets.insert(table, {n, String.duplicate("x", 100)})
    Process.sleep(1)
    fill(table, n + 1)
  end

  defp spin(name) do
    Process.register(self(), name)
    spin()
  end

  defp spin do
    Enum.sum(1..100)
    Process.sleep(1)
    spin()
  end

  @session_name :phantom_runtime_trace

  defp await_session(tries \\ 100) do
    cond do
      Keyword.has_key?(:trace.session_info(:all), @session_name) -> :ok
      tries == 0 -> flunk("no trace session started")
      true -> Process.sleep(10) && await_session(tries - 1)
    end
  end

  defp refute_session(tries \\ 100) do
    cond do
      not Keyword.has_key?(:trace.session_info(:all), @session_name) -> :ok
      tries == 0 -> flunk("a trace session was left behind")
      true -> Process.sleep(10) && refute_session(tries - 1)
    end
  end
end
