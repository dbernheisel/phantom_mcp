defmodule Phantom.Tools.RuntimeTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime

  @runtime_tools ~w[runtime_memory runtime_processes runtime_process runtime_ets
                    runtime_port runtime_ports runtime_supervisors runtime_trace runtime_call_latency
                    runtime_errors runtime_eval runtime_phoenix runtime_db_pool
                    runtime_telemetry runtime_oban runtime_system runtime_os
                    runtime_metrics runtime_db_stats runtime_broadway]a

  defmodule Router do
    use Phantom.Router, name: "Runtime", vsn: "1.0"

    mount_runtime_tools()
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeCapped", vsn: "1.0"

    mount_runtime_tools only: [
                          :runtime_processes,
                          runtime_ets: [max_bytes: 1_000, max_rows: 100],
                          runtime_trace: [max_events: 5],
                          runtime_call_latency: [max_events: 5],
                          runtime_eval: [timeout: 100]
                        ],
                        max_rows: 2
  end

  defmodule ExceptRouter do
    use Phantom.Router, name: "RuntimeExcept", vsn: "1.0"

    mount_runtime_tools except: [:runtime_eval, :runtime_os], max_rows: 2
  end

  defmodule EnvRouter do
    use Phantom.Router, name: "RuntimeEnv", vsn: "1.0"

    mount_runtime_tools only: [
                          runtime_system: [
                            env_keys: ["PHANTOM_RUNTIME_NAMED", "PHANTOM_RUNTIME_UNSET"]
                          ]
                        ]
  end

  # The test application of "shows the version of the router's application".
  defmodule AppRouter do
    use Phantom.Router, name: "RuntimeApp", vsn: "1.0"

    mount_runtime_tools only: [:runtime_system]
  end

  defmodule Holder do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}
  end

  # Starts its children from the application's `mod` argument.
  defmodule LinkedApp do
    use Application

    @impl true
    def start(_type, children), do: Supervisor.start_link(children, strategy: :one_for_one)
  end

  # A worker that runs a function, such as one that starts helpers, in init/1.
  defmodule Linker do
    use GenServer

    def child_spec({id, fun}), do: %{id: id, start: {GenServer, :start_link, [__MODULE__, fun]}}

    @impl true
    def init(fun) do
      fun.()
      {:ok, nil}
    end
  end

  # Each request names its kind first and how long handling it takes.
  defmodule Latency do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:hold, gate}, _from, state),
      do: {:reply, GenServer.call(gate, :pass, :infinity), state}

    def handle_call({kind, ms, _payload}, from, state), do: handle_call({kind, ms}, from, state)

    def handle_call({_kind, ms}, _from, state) do
      Process.sleep(ms)
      {:reply, :ok, state}
    end

    @impl true
    def handle_cast({_kind, ms}, state) do
      Process.sleep(ms)
      {:noreply, state}
    end

    @impl true
    def handle_info(:await, state) do
      Task.async(fn -> :ok end) |> Task.await()
      {:noreply, state}
    end

    def handle_info({:write, device}, state) do
      IO.write(device, "x")
      {:noreply, state}
    end

    def handle_info({_kind, ms}, state) when is_integer(ms) do
      Process.sleep(ms)
      {:noreply, state}
    end

    def handle_info(_message, state), do: {:noreply, state}
  end

  defmodule Traced do
    def work(n), do: n + 1
  end

  # Stand in for Phoenix endpoints. The code reloader asks an endpoint which
  # apps to recompile; none, so reloading compiles nothing.
  defmodule ReloadingEndpoint do
    def config(:code_reloader), do: true
    def config(:reloadable_compilers), do: [:elixir]

    def config(:reloadable_apps) do
      if pid = Process.whereis(Phantom.Tools.RuntimeTest.ReloadWatcher), do: send(pid, :reloaded)
      []
    end
  end

  defmodule NotReloadingEndpoint do
    def config(:code_reloader), do: false
  end

  defmodule ReloadRouter do
    use Phantom.Router, name: "RuntimeReload", vsn: "1.0"

    mount_runtime_tools only: [:runtime_eval],
                        endpoint: Phantom.Tools.RuntimeTest.ReloadingEndpoint
  end

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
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

  # A registered process with a label, after running `setup`.
  defp labeled(label, name, setup \\ fn -> :ok end) do
    parent = self()

    pid =
      spawn_link(fn ->
        Process.register(self(), name)
        Process.set_label(label)
        setup.()
        send(parent, {:labeled, self()})
        receive do: (:never -> :ok)
      end)

    assert_receive {:labeled, ^pid}
    pid
  end

  describe "declarations" do
    test "every tool lists with a description and schemas" do
      tools = Router.__phantom__(:info).tools

      for name <- @runtime_tools do
        tool = Enum.find(tools, &(&1.name == to_string(name)))

        assert is_binary(tool.description) and tool.description != "",
               "#{name} has no description"

        assert %Phantom.Tool.JSONSchema{} = tool.input_schema
        assert %Phantom.Tool.JSONSchema{} = tool.output_schema
      end
    end

    test "only mounts the tools named" do
      assert CappedRouter.__phantom__(:info).tools |> Enum.map(& &1.name) |> Enum.sort() ==
               ~w[runtime_call_latency runtime_ets runtime_eval runtime_processes runtime_trace]
    end

    test "an unknown tool name doesn't compile" do
      assert_raise CompileError, ~r/no tools named \[:runtime_nope\]/, fn ->
        defmodule UnknownTool do
          use Phantom.Router, name: "Unknown", vsn: "1.0"
          mount_runtime_tools only: [:runtime_nope]
        end
      end
    end

    test "mounts all but the tools in :except, with the options" do
      names = Enum.map(ExceptRouter.__phantom__(:info).tools, &String.to_atom(&1.name))
      assert Enum.sort(names) == Enum.sort(@runtime_tools -- [:runtime_eval, :runtime_os])
      refute function_exported?(ExceptRouter, :runtime_eval, 2)

      Phantom.Test.start(router: ExceptRouter)

      assert %{rows: [_, _]} =
               ExceptRouter |> build_session() |> call_tool(:runtime_processes) |> structured()
    end

    # Ignoring a misspelled name would mount the tool it was meant to leave out.
    test "an unknown tool name in :except doesn't compile" do
      assert_raise CompileError, ~r/no tools named \[:runtime_evil\]/, fn ->
        defmodule UnknownExcept do
          use Phantom.Router, name: "UnknownExcept", vsn: "1.0"
          mount_runtime_tools except: [:runtime_evil]
        end
      end
    end

    test "anything but tool names in :except doesn't compile" do
      assert_raise CompileError, ~r/takes tool names in :except, got: @hidden/, fn ->
        defmodule InvalidExcept do
          use Phantom.Router, name: "InvalidExcept", vsn: "1.0"
          @hidden [:runtime_eval]
          mount_runtime_tools except: @hidden
        end
      end
    end

    test ":only and :except together don't compile" do
      assert_raise CompileError, ~r/takes :only or :except, not both/, fn ->
        defmodule OnlyAndExcept do
          use Phantom.Router, name: "OnlyAndExcept", vsn: "1.0"
          mount_runtime_tools only: [:runtime_memory], except: [:runtime_eval]
        end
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
      assert delta.io_input_bytes >= 0 and delta.io_output_bytes >= 0
      assert is_integer(delta.cpu_run_queue) and is_integer(delta.io_run_queue)
    end

    test "reports the total I/O of ports", %{session: session} do
      bytes = 100_000
      %{rows: [before]} = session |> call_tool(:runtime_memory) |> structured()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, server} = :gen_tcp.accept(listener)
      :ok = :gen_tcp.send(client, :binary.copy("x", bytes))
      {:ok, _data} = :gen_tcp.recv(server, bytes)

      %{rows: [later]} = session |> call_tool(:runtime_memory) |> structured()

      assert later.io_output_bytes - before.io_output_bytes >= bytes
      assert later.io_input_bytes - before.io_input_bytes >= bytes
    end

    test "splits the run queue into CPU and I/O", %{session: session} do
      assert %{rows: [row]} = session |> call_tool(:runtime_memory) |> structured()

      assert row.cpu_run_queue >= 0 and row.io_run_queue >= 0
      assert row.run_queue == row.cpu_run_queue + row.io_run_queue
    end

    test "leaves the split by allocator out unless asked", %{session: session} do
      assert %{rows: [row]} = session |> call_tool(:runtime_memory) |> structured()
      refute Map.has_key?(row, :allocators)

      assert %{rows: [row]} =
               session |> call_tool(:runtime_memory, %{allocators: false}) |> structured()

      refute Map.has_key?(row, :allocators)
    end

    test "with allocators, splits the allocated memory by allocator", %{session: session} do
      assert %{rows: [%{allocators: allocators} = row]} =
               session |> call_tool(:runtime_memory, %{allocators: true}) |> structured()

      names = Enum.map(allocators, & &1.name)
      assert "binary_alloc" in names and "eheap_alloc" in names

      assert Enum.sum_by(allocators, & &1.allocated_bytes) == row.allocated_bytes
      assert Enum.sum_by(allocators, & &1.used_bytes) == row.allocator_used_bytes

      for allocator <- allocators do
        assert allocator.max_allocated_bytes >= allocator.allocated_bytes
        assert allocator.allocated_bytes >= allocator.used_bytes
      end

      assert allocators == Enum.sort_by(allocators, & &1.allocated_bytes, :desc)
    end

    test "takes the allocator's maximum since the node started", %{session: session} do
      peak = 64 * 1024 * 1024
      Task.await(Task.async(fn -> byte_size(:binary.copy("x", peak)) end))

      # Reading twice resets the maximum "since the last call".
      for _ <- 1..2 do
        assert %{rows: [%{allocators: allocators}]} =
                 session |> call_tool(:runtime_memory, %{allocators: true}) |> structured()

        assert %{max_allocated_bytes: max} = Enum.find(allocators, &(&1.name == "binary_alloc"))
        assert max >= peak
      end
    end

    test "counts the carriers that fragmentation leaves in the shared pool", %{session: session} do
      fragment_binaries()

      assert %{rows: [%{allocators: allocators}]} =
               session |> call_tool(:runtime_memory, %{allocators: true}) |> structured()

      pooled = pooled_bytes(:binary_alloc)
      assert pooled > 5_000_000

      # Other tests move carriers in and out of the pool meanwhile.
      assert %{allocated_bytes: allocated} = Enum.find(allocators, &(&1.name == "binary_alloc"))
      assert allocated >= pooled * 0.9
    end
  end

  # Processes that each keep a few of the many binaries they made, so most of
  # the memory in their carriers is free.
  defp fragment_binaries do
    parent = self()

    pids =
      for _ <- 1..100 do
        spawn_link(fn ->
          binaries = for n <- 1..1_000, do: {n, :binary.copy("x", 1_000)}
          kept = for {n, binary} <- binaries, rem(n, 100) == 0, do: binary
          :erlang.garbage_collect()
          send(parent, {:fragmented, self()})
          receive do: (:never -> kept)
        end)
      end

    for pid <- pids, do: assert_receive({:fragmented, ^pid}, 5_000)
  end

  defp pooled_bytes(allocator) do
    for {:instance, _, props} <- :erlang.system_info({:allocator, allocator}),
        {:mbcs_pool, stats} <- props,
        reduce: 0 do
      sum -> sum + stats[:carriers_size]
    end
  end

  describe "runtime_system" do
    test "reports the versions and architecture", %{session: session} do
      assert %{rows: [row], truncated: false, errors: []} =
               session |> call_tool(:runtime_system) |> structured()

      assert row.node == local()
      assert row.otp_release == System.otp_release()
      assert row.erts_version == to_string(:erlang.system_info(:version))
      assert row.elixir_version == System.version()
      assert row.phoenix_version == to_string(Application.spec(:phoenix, :vsn))
      assert row.system_architecture == to_string(:erlang.system_info(:system_architecture))
    end

    test "lists every loaded application and whether it's started",
         %{session: session, test: test} do
      load_app(test, description: ~c"Loaded – not started", vsn: ~c"1.2.3")

      assert %{rows: [%{applications: applications, application_count: count}]} =
               session |> call_tool(:runtime_system) |> structured()

      # Tests running at the same time load and unload their own.
      assert count == length(applications)

      assert %{version: "1.2.3", description: "Loaded – not started", started: false} =
               Enum.find(applications, &(&1.name == to_string(test)))

      vsn = to_string(Application.spec(:stdlib, :vsn))

      assert %{version: ^vsn, description: "ERTS" <> _, started: true} =
               Enum.find(applications, &(&1.name == "stdlib"))

      names = Enum.map(applications, & &1.name)
      assert names == Enum.sort(names)
    end

    test "shows the version of the router's application", %{session: session, test: test} do
      assert %{rows: [%{app: nil, app_version: nil}]} =
               session |> call_tool(:runtime_system) |> structured()

      load_app(test, vsn: ~c"4.5.6", modules: [AppRouter])
      Phantom.Test.start(router: AppRouter)
      app = to_string(test)

      assert %{rows: [%{app: ^app, app_version: "4.5.6"}]} =
               AppRouter |> build_session() |> call_tool(:runtime_system) |> structured()
    end

    test "shows no environment variable by default", %{session: session} do
      System.put_env("PHANTOM_RUNTIME_SECRET", "s3cr3t-env")
      on_exit(fn -> System.delete_env("PHANTOM_RUNTIME_SECRET") end)

      result = call_tool(session, :runtime_system)
      assert %{rows: [%{env: env}]} = structured(result)
      assert env == %{}
      refute JSON.encode!(result) =~ "s3cr3t-env"
    end

    test "shows only the environment variables named in env_keys" do
      System.put_env(%{"PHANTOM_RUNTIME_NAMED" => "shown", "PHANTOM_RUNTIME_OTHER" => "s3cr3t"})

      on_exit(fn ->
        System.delete_env("PHANTOM_RUNTIME_NAMED")
        System.delete_env("PHANTOM_RUNTIME_OTHER")
      end)

      Phantom.Test.start(router: EnvRouter)
      result = EnvRouter |> build_session() |> call_tool(:runtime_system)

      assert %{rows: [%{env: env}]} = structured(result)
      assert env == %{"PHANTOM_RUNTIME_NAMED" => "shown", "PHANTOM_RUNTIME_UNSET" => nil}
      refute JSON.encode!(result) =~ "s3cr3t"
    end

    test "a call can't name environment variables", %{session: session} do
      {:reply, result, _session} = Runtime.runtime_system(%{"env_keys" => ["PATH"]}, session)
      assert %{rows: [%{env: env}]} = structured(result)
      assert env == %{}
    end

    test "cuts the applications to the byte cap and keeps the versions", %{session: session} do
      {:reply, result, _session} = Runtime.runtime_system(%{}, session, max_bytes: 2_000)

      assert %{rows: [row] = rows, truncated: true, notes: notes} = structured(result)
      assert byte_size(JSON.encode!(rows)) <= 2_000
      assert row.elixir_version == System.version()
      assert [_ | _] = row.applications
      assert row.application_count > length(row.applications)
      assert Enum.any?(notes, &(&1 =~ "to fit"))
    end

    test "looks at max_collect applications at most", %{session: session} do
      {:reply, result, _session} = Runtime.runtime_system(%{}, session, max_collect: 2)

      assert %{rows: [%{applications: [_, _], application_count: count}], notes: notes} =
               structured(result)

      assert count > 2
      assert Enum.any?(notes, &(&1 =~ "first 2 applications"))
    end
  end

  # Loads an application without starting it.
  defp load_app(name, keys) do
    keys = Keyword.merge([applications: [:kernel, :stdlib]], keys)
    :ok = :application.load({:application, name, keys})
    on_exit(fn -> Application.unload(name) end)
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

    test "shows each process's label", %{session: session, test: test} do
      name = :"#{test}"
      labeled({:import_job, 42}, name)

      assert %{rows: [%{label: "{:import_job, 42}"}]} =
               session
               |> call_tool(:runtime_processes, %{registered_name: inspect(name)})
               |> structured()
    end

    test "keeps only the processes that run a LiveView", %{session: session, test: test} do
      for {live_view, name} <- [
            {ShopWeb.HomeLive, :"#{test} shop"},
            {MyApp.ShopWeb.HomeLive, :"#{test} other"}
          ],
          do: labeled({Phoenix.LiveView, live_view, "lv:phx-1"}, name)

      assert %{rows: [row], truncated: false} =
               session
               |> call_tool(:runtime_processes, %{live_view: "ShopWeb.HomeLive", limit: 1})
               |> structured()

      assert row.registered_name == inspect(:"#{test} shop")
      assert row.label == ~s({Phoenix.LiveView, ShopWeb.HomeLive, "lv:phx-1"})
    end

    test "finds a part of the label, the registered name or the initial call", ctx do
      named = labeled(nil, :"#{ctx.test} Pricing")
      labeled = labeled({:import_job, ctx.test}, :"#{ctx.test} labeled")
      holder = start_supervised!({Holder, nil})

      for {name, pid} <- [
            {"#{ctx.test} Pricing", named},
            {"{:import_job, :\"#{ctx.test}", labeled},
            {"RuntimeTest.Holder.init", holder}
          ],
          name <- [name, String.upcase(name)] do
        pid = inspect(pid)

        assert %{rows: [%{pid: ^pid}]} =
                 ctx.session |> call_tool(:runtime_processes, %{name: name}) |> structured()
      end
    end

    test "finds a name together with another filter only where both match", ctx do
      labeled({:import_job, 1}, :"#{ctx.test} one")
      two = labeled({:import_job, 2}, :"#{ctx.test} two")

      find = fn name ->
        args = %{name: name, registered_name: "#{ctx.test} two"}
        ctx.session |> call_tool(:runtime_processes, args) |> structured()
      end

      assert %{rows: [row]} = find.("import_job")
      assert row.pid == inspect(two)
      assert %{rows: []} = find.("{:import_job, 1}")
    end

    test "finds no process by the masked ID in a Phoenix socket's label", ctx do
      labeled({Phoenix.Socket, MyApp.UserSocket, "users_sessions:c3VwZXI"}, :"#{ctx.test}")

      find = fn name ->
        args = %{name: name, registered_name: "#{ctx.test}"}
        ctx.session |> call_tool(:runtime_processes, args) |> structured()
      end

      assert %{rows: [_]} = find.("users_sessions:")
      assert %{rows: []} = find.("c3VwZXI")
    end

    test "ranks by heap size, in words as runtime_process has it", ctx do
      small = labeled(:small, :"#{ctx.test} small")

      large =
        labeled(:large, :"#{ctx.test} large", fn ->
          :erlang.process_flag(:min_heap_size, 500_000) && :erlang.garbage_collect()
        end)

      args = %{registered_name: "#{ctx.test}", order_by: "total_heap_size"}

      assert %{rows: [first, second]} =
               ctx.session |> call_tool(:runtime_processes, args) |> structured()

      assert {first.pid, second.pid} == {inspect(large), inspect(small)}
      assert {:total_heap_size, first.total_heap_size} == Process.info(large, :total_heap_size)

      assert %{rows: [%{total_heap_size: total}]} =
               ctx.session
               |> call_tool(:runtime_processes, %{
                 registered_name: "#{ctx.test}",
                 group_by: "initial_call",
                 order_by: "total_heap_size"
               })
               |> structured()

      assert total == first.total_heap_size + second.total_heap_size

      assert %{rows: [%{total_heap_size_delta: 0}, _]} =
               ctx.session
               |> call_tool(:runtime_processes, Map.put(args, :window_ms, 1))
               |> structured()
    end

    test "ranks the other way from code, before the cut", ctx do
      for {name, waiting} <- [few: 9, more: 10, most: 100] do
        pid = labeled(name, :"#{ctx.test} #{name}")
        for n <- 1..waiting, do: send(pid, {:msg, n})
      end

      args = %{"registered_name" => "#{ctx.test}", "order_by" => "message_queue_len"}

      waiting = fn args ->
        {:ok, %{rows: rows}} = Phantom.Tools.Runtime.processes(args)
        Enum.map(rows, & &1.message_queue_len)
      end

      assert waiting.(args) == [100, 10, 9]
      assert waiting.(Map.put(args, "direction", "desc")) == [100, 10, 9]
      assert waiting.(Map.put(args, "direction", "asc")) == [9, 10, 100]
      assert waiting.(Map.merge(args, %{"direction" => "asc", "limit" => 2})) == [9, 10]
    end

    test "answers a node on 0.10.0-rc.1, which sends no live_view, name or direction", %{
      test: test
    } do
      labeled(:rc_1, :"#{test}")

      opts = %{
        registered_name: inspect(:"#{test}"),
        initial_call: nil,
        application: nil,
        group_by: nil,
        order_by: :memory,
        limit: 1,
        window_ms: 0,
        max_collect: 100_000
      }

      assert %{rows: [_], total: 1} = Phantom.Tools.Runtime.Collect.processes(opts)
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

    test "shows its label, group leader, stack, GC settings, error handler and who it suspends",
         %{session: session, test: test} do
      suspended = start_supervised!({Holder, nil})

      pid =
        labeled({:import_job, 42}, :"#{test}", fn ->
          :erlang.process_flag(:fullsweep_after, 7)
          :erlang.suspend_process(suspended)
        end)

      assert %{rows: [row]} =
               session |> call_tool(:runtime_process, %{process: inspect(pid)}) |> structured()

      assert row.label == "{:import_job, 42}"
      assert row.group_leader == inspect(Process.group_leader())
      assert is_integer(row.stack_size)

      assert %{fullsweep_after: 7, minor_gcs: _, max_heap_size: %{size: _}} =
               row.garbage_collection

      assert row.error_handler == "error_handler"
      assert row.suspending == [%{process: inspect(suspended), active: 1, outstanding: 0}]
    end

    test "shows a port that it monitors by name by its ID, unlike a process",
         %{session: session, test: test} do
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
      Process.register(port, :"#{test} port")
      Process.register(self(), :"#{test} process")

      pid =
        labeled(:monitoring, test, fn ->
          :erlang.monitor(:port, :"#{test} port")
          Process.monitor(:"#{test} process")
        end)

      assert %{rows: [%{monitors: monitors}]} =
               session |> call_tool(:runtime_process, %{process: inspect(pid)}) |> structured()

      assert Enum.sort(monitors) ==
               Enum.sort([inspect(port), inspect({:"#{test} process", node()})])
    end

    test "shows a label as Elixir writes it, and cuts a long one",
         %{session: session, test: test} do
      labels = [
        {:idle, ":idle"},
        {MyApp.Importer, "MyApp.Importer"},
        {{MyApp.Importer, :run, {:page, 7}}, "{MyApp.Importer, :run, {:page, 7}}"},
        {"import 42", ~s("import 42")},
        {%{id: 42}, "%{id: 42}"},
        {<<255>>, "<<255>>"},
        {Enum.to_list(1..1_000), inspect(Enum.to_list(1..1_000), limit: 20)},
        {String.duplicate("a", 1_000),
         inspect(String.duplicate("a", 1_000), printable_limit: 200)}
      ]

      for {{label, shown}, index} <- Enum.with_index(labels) do
        pid = labeled(label, :"#{test} #{index}")

        assert %{rows: [%{label: ^shown}]} =
                 session |> call_tool(:runtime_process, %{process: inspect(pid)}) |> structured()
      end
    end

    test "masks the ID of a Phoenix socket, which can be a login token",
         %{session: session, test: test} do
      for {id, shown} <- [
            {"users_sessions:c3VwZXItc2VjcmV0LXRva2Vu", ~s("users_sessions:*")},
            {"users_socket:42", ~s("users_socket:*")},
            {nil, "nil"}
          ] do
        pid = labeled({Phoenix.Socket, MyApp.UserSocket, id}, :"#{test} #{shown}")
        label = "{Phoenix.Socket, MyApp.UserSocket, #{shown}}"

        assert %{rows: [%{label: ^label}]} =
                 session |> call_tool(:runtime_process, %{process: inspect(pid)}) |> structured()
      end
    end

    test "has no label when the process set none", %{session: session} do
      pid = start_supervised!({Holder, nil})

      assert %{rows: [%{label: nil, suspending: []}]} =
               session |> call_tool(:runtime_process, %{process: inspect(pid)}) |> structured()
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

      assert byte_size(JSON.encode!(rows)) <= 1_000
      assert length(rows) > 2, "the tool's own max_rows should override the shared one"
    end
  end

  describe "ets_table/2" do
    test "reads one table with its owner, heir and who has it fixed", %{test: test} do
      heir = start_supervised!({Agent, fn -> :ok end})
      table = :ets.new(test, [:named_table, :public, {:heir, heir, nil}])
      :ets.insert(table, {:key, "s3cr3t"})
      :ets.safe_fixtable(table, true)

      assert {:ok, %{rows: [row]}} = Phantom.Tools.Runtime.ets_table(%{"table" => inspect(table)})
      assert row.name == inspect(table)
      assert row.size == 1
      assert row.owner == inspect(self())
      assert row.heir == inspect(heir)
      assert row.fixed_by == [inspect(self())]
      refute inspect(row) =~ "s3cr3t"
      # Or the heir gets it, and logs that it did.
      :ets.delete(table)
    end

    test "finds an unnamed table by its ID, and says when there's none" do
      table = :ets.new(:shared_name, [])
      id = inspect(table)

      assert {:ok, %{rows: [%{id: ^id, heir: nil, fixed_by: []}]}} =
               Phantom.Tools.Runtime.ets_table(%{"table" => id})

      :ets.delete(table)

      assert Phantom.Tools.Runtime.ets_table(%{"table" => id}) ==
               {:error, "There's no ETS table #{id}."}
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

    test "lists TCP listeners on both backends with state, type and module",
         %{session: session} do
      {:ok, default} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, socket} = :gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1})
      rows = port_rows(session, %{"name" => "tcp"})

      assert %{type: "stream", module: "inet_tcp", name: "tcp_inet"} =
               default_row = row_at(rows, default)

      assert "listen" in default_row.state
      assert default_row.port == inspect(default)

      assert %{type: "stream", module: "gen_tcp_socket", port: nil, queue_size: nil, os_pid: nil} =
               socket_row = row_at(rows, socket)

      assert "listening" in socket_row.state
      assert socket_row.owner == inspect(self())
    end

    test "lists UDP sockets on both backends with state, type and module", %{session: session} do
      {:ok, default} = :gen_udp.open(0, ip: {127, 0, 0, 1})
      {:ok, socket} = :gen_udp.open(0, inet_backend: :socket, ip: {127, 0, 0, 1})
      rows = port_rows(session, %{"name" => "udp"})

      assert %{type: "dgram", module: "inet_udp", state: ["open"]} = row_at(rows, default)

      assert %{type: "dgram", module: "gen_udp_socket", port: nil} =
               socket_row = row_at(rows, socket)

      assert "bound" in socket_row.state
      assert socket_row.owner == inspect(self())
    end

    test "reports a socket's peer, bytes and current owner", %{session: session} do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false)
      {:ok, port} = :inet.port(listener)

      {:ok, client} =
        :gen_tcp.connect({127, 0, 0, 1}, port, inet_backend: :socket, active: false)

      {:ok, server} = :gen_tcp.accept(listener)
      :ok = :gen_tcp.send(client, "hello")
      :ok = :gen_tcp.send(server, "hi")
      {:ok, ~c"hi"} = :gen_tcp.recv(client, 2)

      owner = start_supervised!({Holder, nil})
      :ok = :gen_tcp.controlling_process(client, owner)

      row = session |> port_rows(%{"name" => "tcp"}) |> row_at(client)
      assert %{output: 5, input: 2} = row
      assert row.peer_address == "127.0.0.1:#{port}"
      assert "connected" in row.state
      assert row.owner == inspect(owner)
    end

    test "lists Unix domain sockets and those opened with :socket", %{session: session} do
      path = Path.join(System.tmp_dir!(), "phantom-#{System.unique_integer([:positive])}.sock")
      on_exit(fn -> File.rm(path) end)
      {:ok, _local} = :gen_tcp.listen(0, inet_backend: :socket, ifaddr: {:local, path})

      {:ok, raw} = :socket.open(:inet, :stream, :tcp)
      :ok = :socket.bind(raw, %{family: :inet, addr: {127, 0, 0, 1}, port: 0})
      {:ok, %{port: raw_port}} = :socket.sockname(raw)

      rows = port_rows(session, %{"name" => "socket"})

      assert %{module: "gen_tcp_socket", type: "stream"} =
               Enum.find(rows, &(&1.local_address == path))

      raw_row = Enum.find(rows, &(&1.local_address == "127.0.0.1:#{raw_port}"))
      assert %{module: "socket", type: "stream"} = raw_row
      assert raw_row.owner == inspect(self())
    end

    test "leaves the state, type and module of other ports empty", %{session: session} do
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])

      assert %{state: nil, type: nil, module: nil} =
               session |> port_rows(%{}) |> Enum.find(&(&1.port == inspect(port)))
    end

    test "doesn't wait on a socket's process", %{session: session} do
      {:ok, socket} = :gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1})
      {:"$inet", :gen_tcp_socket, {server, _socket}} = socket
      {:ok, port} = :inet.port(socket)
      :ok = :sys.suspend(server)

      rows = port_rows(session, %{"name" => "gen_tcp_socket"})
      assert Enum.any?(rows, &(&1.local_address == "127.0.0.1:#{port}"))

      :ok = :sys.resume(server)
    end

    test "ranks sockets, which have no queue size, below a port with a queue",
         %{session: session} do
      {:ok, _socket} = :gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1})
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false, recbuf: 1_024)
      {:ok, port} = :inet.port(listener)

      {:ok, client} =
        :gen_tcp.connect({127, 0, 0, 1}, port, sndbuf: 1_024, high_watermark: 50_000_000)

      :ok = :gen_tcp.send(client, :binary.copy("x", 20_000_000))

      assert [%{queue_size: queue_size} | _] = port_rows(session, %{})
      assert is_integer(queue_size) and queue_size > 0
    end

    test "caps ports and sockets looked at together and says so", %{session: session} do
      {:ok, _socket} = :gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1})

      assert %{rows: [_], notes: notes} = ports(session, %{}, max_collect: 1)
      assert "Looked at the first 1 ports and sockets only." in notes
    end

    test "cuts sockets over the byte cap and says so", %{session: session} do
      for _ <- 1..5 do
        {:ok, _} = :gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1})
      end

      assert %{rows: [_ | _] = rows, truncated: true, notes: notes} =
               ports(session, %{"name" => "gen_tcp_socket"}, max_bytes: 1_000)

      assert byte_size(JSON.encode!(rows)) <= 1_000
      assert Enum.any?(notes, &(&1 =~ ~r/^Showing \d+ of \d+ rows\.$/))
    end
  end

  # With room for the ports of the tests running at the same time.
  defp port_rows(session, args),
    do: ports(session, args, max_rows: 10_000, max_bytes: 10_000_000).rows

  defp ports(session, args, opts) do
    {:reply, result, _session} = Runtime.runtime_ports(args, session, opts)
    structured(result)
  end

  defp row_at(rows, socket) do
    {:ok, port} = :inet.port(socket)
    Enum.find(rows, &(&1.local_address == "127.0.0.1:#{port}"))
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

    test "lists a helper linked to a worker under it, marked linked", context do
      parent = self()

      start_app(context, [
        {Linker,
         {:worker,
          fn ->
            {:ok, helper} = Holder.start_link(nil)
            send(parent, {:pids, self(), helper})
          end}},
        Supervisor.child_spec({Holder, nil}, id: :other)
      ])

      assert_receive {:pids, worker, helper}
      {worker, helper} = {inspect(worker), inspect(helper)}

      assert %{rows: rows, truncated: false} = tree(context)

      assert [
               %{id: ":other", linked_to: nil},
               %{id: ":worker", pid: ^worker, depth: 0, type: "worker", linked_to: nil},
               %{pid: ^helper, depth: 1, type: "linked", linked_to: ^worker} = linked
             ] = rows

      assert %{id: nil, supervisor: nil, status: "running"} = linked
      assert linked.module == "Phantom.Tools.RuntimeTest.Holder"
    end

    test "has the label of a child and of a helper", context do
      labeled = fn label -> fn -> Process.set_label({label, 42}) end end

      start_app(context, [
        Supervisor.child_spec({Agent, labeled.(:import_job)}, id: :labeled),
        Supervisor.child_spec({Holder, nil}, id: :unlabeled),
        {Linker, {:worker, fn -> Agent.start_link(labeled.(:helper)) end}}
      ])

      assert %{rows: rows} = tree(context)

      assert Enum.sort(for row <- rows, do: {row.id, row.label}) == [
               {nil, "{:helper, 42}"},
               {":labeled", "{:import_job, 42}"},
               {":unlabeled", nil},
               {":worker", nil}
             ]
    end

    test "follows a helper to its own helpers and a linked supervisor to its children",
         context do
      parent = self()

      start_app(context, [
        {Linker,
         {:worker,
          fn ->
            {:ok, supervisor} =
              Supervisor.start_link([{Holder, nil}], strategy: :one_for_one)

            {:ok, helper} =
              GenServer.start_link(Linker, fn ->
                {:ok, nested} = Holder.start_link(nil)
                send(parent, {:nested, nested})
              end)

            send(parent, {:pids, self(), supervisor, helper})
          end}}
      ])

      assert_receive {:nested, nested}
      assert_receive {:pids, worker, supervisor, helper}
      assert %{rows: [%{id: ":worker"} | linked]} = tree(context)

      assert linked
             |> Enum.map(&{&1.type, &1.depth, &1.linked_to || &1.supervisor})
             |> Enum.sort() ==
               Enum.sort([
                 {"linked", 1, inspect(worker)},
                 {"worker", 2, inspect(supervisor)},
                 {"linked", 1, inspect(worker)},
                 {"linked", 2, inspect(helper)}
               ])

      assert inspect(nested) in Enum.map(linked, & &1.pid)
      assert Enum.uniq_by(linked, & &1.pid) == linked
    end

    test "doesn't mark a supervised process or another application's as linked", context do
      nested = :"#{context.test} nested"
      plain = :"#{context.test} plain"
      indirect = :"#{context.test} indirect"

      supervisor = fn id, children ->
        %{
          id: id,
          type: :supervisor,
          start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
        }
      end

      held = [
        %{id: :held, start: {GenServer, :start_link, [Holder, nil, [name: nested]]}},
        %{id: :plain, start: {__MODULE__, :start_plain, [plain]}}
      ]

      {:ok, other_server} = GenServer.start(Holder, nil)
      other_process = spawn(fn -> receive do: (:never -> :ok) end)

      start_app(context, [
        %{id: :indirect, start: {__MODULE__, :start_indirect, [indirect]}},
        supervisor.(:outer, [supervisor.(:inner, held)]),
        {Linker,
         {:worker,
          fn ->
            for name <- [nested, plain, indirect], do: Process.link(Process.whereis(name))
            Process.link(other_server)
            Process.link(other_process)
          end}}
      ])

      # With max_depth 1, the walk stops above the inner supervisor's children.
      for args <- [%{}, %{"max_depth" => 1}] do
        assert %{rows: [_ | _] = rows} = tree(context, args)
        assert Enum.all?(rows, &(&1.linked_to == nil))
      end
    end

    test "lists linked processes within the depth, row and collection caps", context do
      start_app(context, [
        {Linker, {:worker, fn -> for _ <- 1..5, do: {:ok, _} = Holder.start_link(nil) end}}
      ])

      assert %{rows: [%{id: ":worker"}]} = tree(context, %{"max_depth" => 0})

      assert %{rows: [%{id: ":worker"}, %{type: "linked"}], truncated: true} =
               tree(context, %{"limit" => 2})

      assert %{rows: rows, notes: notes, truncated: true} = tree(context, %{}, max_collect: 3)
      assert length(rows) == 3
      assert "Looked at the first 3 links of workers only." in notes
    end

    test "says it's truncated only when the cap left links unread", context do
      start_app(context, [{Linker, {:worker, fn -> {:ok, _} = Holder.start_link(nil) end}}])

      # The worker's links to its supervisor and its helper, and the helper's to it.
      assert %{rows: [_worker, %{type: "linked"}], truncated: false, notes: []} =
               tree(context, %{}, max_collect: 3)

      for max <- [1, 2] do
        assert %{truncated: true, notes: notes} = tree(context, %{}, max_collect: max)
        assert "Looked at the first #{max} links of workers only." in notes
      end
    end

    test "reads no more links or processes once the cap is reached", context do
      helpers = fn -> for _ <- 1..50, do: {:ok, _} = Holder.start_link(nil) end
      start_app(context, [{Linker, {:first, helpers}}, {Linker, {:second, helpers}}])

      # The first worker's links use up the cap, so the second's aren't read.
      reads = process_reads(fn -> tree(context, %{"max_depth" => 1}, max_collect: 5) end)
      assert Enum.count(reads, &(&1 == :links)) == 1
      assert Enum.count(reads, &match?([:group_leader | _], &1)) in 4..5
    end

    test "gives a supervisor that doesn't answer an error row, and keeps the others", context do
      parent = self()

      start_app(context, [
        nested_supervisor(:first),
        nested_supervisor(:stuck),
        nested_supervisor(:last),
        {Linker,
         {:worker,
          fn ->
            {:ok, linked} = Supervisor.start_link([{Holder, nil}], strategy: :one_for_one)
            send(parent, {:linked, linked})
          end}}
      ])

      assert_receive {:linked, linked}
      assert %{rows: before} = tree(context)
      stuck = Enum.find(before, &(&1.id == ":stuck")).pid
      Enum.each([stuck, inspect(linked)], &suspend/1)

      assert %{rows: rows, errors: [], truncated: false} = tree(context)
      {failed, answered} = Enum.split_with(rows, & &1.error)

      assert Enum.sort_by(failed, & &1.supervisor) ==
               Enum.sort_by(
                 for supervisor <- [stuck, inspect(linked)] do
                   %{
                     node: to_string(node()),
                     application: to_string(context.test),
                     supervisor: supervisor,
                     depth: if(supervisor == stuck, do: 1, else: 2),
                     id: nil,
                     pid: nil,
                     status: nil,
                     type: nil,
                     module: nil,
                     label: nil,
                     linked_to: nil,
                     error: "timed out listing children"
                   }
                 end,
                 & &1.supervisor
               )

      assert answered == Enum.reject(before, &(&1.supervisor in [stuck, inspect(linked)]))
    end

    test "returns the rows it has when many supervisors don't answer", context do
      stuck = for i <- 1..12, do: :"stuck#{i}"

      # The last one started is listed first.
      start_app(context, Enum.map(stuck ++ [:answers], &nested_supervisor/1))
      assert %{rows: before} = tree(context)

      pids = for %{id: ":stuck" <> _, pid: pid} <- before, do: pid
      assert length(pids) == 12
      Enum.each(pids, &suspend/1)

      # A fifth of a second for each would take longer than the node's two.
      assert %{rows: rows, errors: []} = tree(context, %{}, timeout: to_timeout(second: 2))
      {failed, answered} = Enum.split_with(rows, & &1.error)

      assert Enum.sort(Enum.map(failed, & &1.supervisor)) == Enum.sort(pids)

      assert failed |> Enum.map(& &1.error) |> Enum.uniq() == [
               "timed out listing children",
               "not asked, as other supervisors took too long"
             ]

      assert answered == Enum.reject(before, &(&1.supervisor in pids))
    end
  end

  defp nested_supervisor(id) do
    %{
      id: id,
      type: :supervisor,
      start: {Supervisor, :start_link, [[{Holder, nil}], [strategy: :one_for_one]]}
    }
  end

  defp suspend("#PID" <> pid), do: pid |> to_charlist() |> :erlang.list_to_pid() |> :sys.suspend()

  # Starts an application of the test's own, with `children` under its top
  # supervisor. A linked process counts as an application's by its group leader.
  defp start_app(%{test: app}, children) do
    :ok =
      :application.load(
        {:application, app,
         mod: {LinkedApp, children}, vsn: ~c"1", applications: [:kernel, :stdlib]}
      )

    on_exit(fn ->
      capture_log(fn -> Application.stop(app) end)
      Application.unload(app)
    end)

    :ok = Application.start(app)
  end

  defp tree(%{session: session, test: app}, args \\ %{}, opts \\ []) do
    args = Map.put(args, "application", to_string(app))
    {:reply, result, _session} = Runtime.runtime_supervisors(args, session, opts)
    structured(result)
  end

  # A supervised process that OTP's proc_lib didn't start, so it has no ancestors.
  def start_plain(name) do
    pid = spawn_link(fn -> receive do: (:never -> :ok) end)
    Process.register(pid, name)
    {:ok, pid}
  end

  # A supervised process that neither its supervisor nor proc_lib started.
  def start_indirect(name) do
    supervisor = self()

    spawn(fn ->
      {:ok, pid} = start_plain(name)
      send(supervisor, {name, pid})
      Process.unlink(pid)
    end)

    receive do
      {^name, pid} ->
        Process.link(pid)
        {:ok, pid}
    end
  end

  # What `fun` asks Process.info/2 for, in this process and those it spawns.
  defp process_reads(fun) do
    parent = self()
    collector = spawn_link(fn -> collect_reads(parent, []) end)
    session = :trace.session_create(:process_reads, collector, [])
    :trace.function(session, {:erlang, :process_info, 2}, true, [])
    :trace.process(session, self(), true, [:call, :set_on_spawn])
    fun.()
    :trace.process(session, self(), false, [:call, :set_on_spawn])
    ref = :trace.delivered(session, :all)
    assert_receive {:trace_delivered, :all, ^ref}
    :trace.session_destroy(session)
    send(collector, :done)
    assert_receive {:reads, reads}
    reads
  end

  defp collect_reads(parent, reads) do
    receive do
      {:trace, _pid, :call, {:erlang, :process_info, [_target, items]}} ->
        collect_reads(parent, [items | reads])

      :done ->
        send(parent, {:reads, reads})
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

    test "a node named more than once is read once", %{session: session} do
      nodes = [local(), "nope@nowhere", local(), "nope@nowhere"]

      assert %{rows: [%{node: node}], errors: [%{node: "nope@nowhere"}]} =
               session |> call_tool(:runtime_memory, %{nodes: nodes}) |> structured()

      assert node == local()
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
        {:runtime_memory, %{allocators: true}},
        {:runtime_system, %{}},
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

    test "messages_to doesn't keep the messages it counts" do
      target = spawn_link(fn -> sink() end)
      test = self()
      args = %{"mode" => "messages_to", "process" => inspect(target), "window_ms" => 10_000}

      # A third of the messages fills its heap, and the trace ends with the last one.
      message = Enum.to_list(1..10_000)
      heap = %{size: 100 * :erts_debug.flat_size(message), kill: true, error_logger: false}

      {tracer, monitor} =
        :erlang.spawn_opt(
          fn -> send(test, {:traced, Runtime.trace(args, max_events: 300)}) end,
          [:monitor, max_heap_size: heap]
        )

      await_session()
      sender = spawn_link(fn -> send_as_read(target, message, tracer) end)

      assert_receive {:DOWN, ^monitor, :process, ^tracer, reason}, to_timeout(second: 15)
      assert reason == :normal
      assert_received {:traced, {:ok, %{rows: [row], truncated: true}}}
      assert %{count: 300, kind: "list", sender: from} = row
      assert from == inspect(sender)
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

      # The trace ends when the target exits, so only a failure waits this long.
      args = %{mode: "exits", process: inspect(target), window_ms: to_timeout(second: 10)}
      timeout = to_timeout(second: 15)
      trace = Task.async(fn -> call_tool(session, :runtime_trace, args, timeout: timeout) end)

      await_traced(target)
      send(target, :go)

      assert %{rows: rows} = trace |> Task.await(timeout) |> structured()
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

  describe "runtime_call_latency" do
    test "splits each call into mailbox wait and handling, by request", %{session: session} do
      server = start_supervised!({Latency, nil})

      rows =
        trace_latency(session, server, fn ->
          1..3
          |> Enum.map(fn _ -> Task.async(fn -> GenServer.call(server, {:work, 20}) end) end)
          |> Task.await_many()
        end)

      assert %{count: 3, handle_p50_us: handle, handle_max_us: handle_max, wait_max_us: wait} =
               row(rows, "calls", "call :work")

      assert handle >= 20_000 and handle_max >= handle
      # The last of three calls sent together waits for the two before it.
      assert wait >= 30_000

      assert %{busy_percent: busy, window_ms: window, handled: 3, queued_before: 0} =
               section(rows, "summary")

      # Busy for at least the three 20 ms calls, give or take rounding.
      assert busy * window / 100 >= 55
    end

    test "reports casts and other messages by kind", %{session: session} do
      server = start_supervised!({Latency, nil})

      rows =
        trace_latency(session, server, fn ->
          GenServer.cast(server, {:bump, 10})
          GenServer.cast(server, {:bump, 10})
          send(server, :tick)
          GenServer.call(server, {:sync, 0})
        end)

      assert %{count: 2, handle_max_us: handle} = row(rows, "messages", "cast :bump")
      assert handle >= 10_000
      assert %{count: 1} = row(rows, "messages", "info :tick")
    end

    test "ranks callers by the time they were blocked", %{session: session} do
      server = start_supervised!({Latency, nil})
      parent = self()

      rows =
        trace_latency(session, server, fn ->
          busy = Task.async(fn -> for _ <- 1..3, do: GenServer.call(server, {:work, 20}) end)
          idle = Task.async(fn -> GenServer.call(server, {:work, 0}) end)
          send(parent, {:callers, busy.pid, idle.pid})
          Task.await_many([busy, idle])
        end)

      assert_received {:callers, busy, idle}
      callers = Enum.filter(rows, &(&1.section == "callers"))

      assert [%{caller: first, calls: 3, blocked_total_us: total}, %{caller: second, calls: 1}] =
               callers

      assert {first, second} == {inspect(busy), inspect(idle)}
      assert total >= 60_000
    end

    test "has a caller's label", %{session: session} do
      server = start_supervised!({Latency, nil})

      caller =
        start_supervised!({Agent, fn -> Process.set_label({:checkout, 42}) end})

      rows =
        trace_latency(session, server, fn ->
          Agent.get(caller, fn _state -> GenServer.call(server, {:work, 0}) end)
        end)

      assert [%{caller: pid, label: "{:checkout, 42}"}] =
               Enum.filter(rows, &(&1.section == "callers"))

      assert pid == inspect(caller)
    end

    test "counts what was queued before the trace without misattributing it",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      gate = gate()
      holding = Task.async(fn -> GenServer.call(server, {:hold, gate}) end)
      assert_receive :held
      GenServer.cast(server, {:queued, 50})
      await_queue(server, 1)

      result =
        trace_latency_result(session, server, fn ->
          send(gate, :open)
          GenServer.cast(server, {:fresh, 0})
        end)

      Task.await(holding)

      assert %{rows: rows, notes: notes} = structured(result)
      assert Enum.any?(notes, &(&1 =~ "1 message was already queued"))
      assert %{queued_before: 1} = section(rows, "summary")
      assert %{count: 1, handle_max_us: handle} = row(rows, "messages", "cast :fresh")
      assert handle < 50_000

      requests = for %{request: request} <- rows, do: request
      refute "call :hold" in requests or "cast :queued" in requests
      refute Enum.any?(requests, &String.starts_with?(&1, "info "))
    end

    test "counts a callback already running when the trace began as busy until it returns",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      gate = gate()
      holding = Task.async(fn -> GenServer.call(server, {:hold, gate}) end)
      assert_receive :held

      rows =
        trace_latency(session, server, fn ->
          Process.sleep(200)
          send(gate, :open)
        end)

      Task.await(holding)

      assert %{busy_percent: busy, window_ms: window, handled: 1} = section(rows, "summary")
      assert busy * window / 100 >= 190
      assert busy < 80
    end

    test "says when a callback running before the trace is still running at its end",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      gate = gate()
      holding = Task.async(fn -> GenServer.call(server, {:hold, gate}) end)
      assert_receive :held

      result = trace_latency_result(session, server, fn -> :ok end, %{window_ms: 300})
      send(gate, :open)
      Task.await(holding)

      assert %{rows: rows, notes: notes} = structured(result)
      assert %{busy_percent: busy, handled: 0} = section(rows, "summary")
      assert busy >= 95
      assert Enum.any?(notes, &(&1 =~ "still running"))
    end

    test "pairs each message with its own callback when a callback receives others itself",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      {:ok, device} = StringIO.open("")

      rows =
        trace_latency(session, server, fn ->
          # Each after the one before is handled, so the replies the callbacks
          # take themselves arrive between them.
          for message <- [:await, {:write, device}, {:slow, 30}, {:tick, 0}] do
            send(server, message)
            GenServer.call(server, {:sync, 0})
          end
        end)

      infos = for %{request: "info " <> _ = request} <- rows, do: request
      assert Enum.sort(infos) == ["info :await", "info :slow", "info :tick", "info :write"]
      assert %{count: 1, handle_max_us: slow} = row(rows, "messages", "info :slow")
      assert slow >= 30_000
      assert %{count: 1, handle_max_us: tick} = row(rows, "messages", "info :tick")
      assert tick < 30_000
      assert %{unmatched: 0} = section(rows, "summary")
    end

    test "a system message queued before the trace doesn't shift later messages",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      gate = gate()
      holding = Task.async(fn -> GenServer.call(server, {:hold, gate}) end)
      assert_receive :held
      get_state = Task.async(fn -> :sys.get_state(server) end)
      await_queue(server, 1)
      GenServer.cast(server, {:queued, 0})
      await_queue(server, 2)

      rows =
        trace_latency(session, server, fn ->
          send(gate, :open)
          GenServer.cast(server, {:b, 0})
          GenServer.cast(server, {:c, 50})
          GenServer.call(server, {:sync, 0})
        end)

      Task.await(holding)
      Task.await(get_state)

      assert %{queued_before: 2} = section(rows, "summary")
      assert %{count: 1, handle_max_us: b} = row(rows, "messages", "cast :b")
      assert b < 50_000
      assert %{count: 1, handle_max_us: c} = row(rows, "messages", "cast :c")
      assert c >= 50_000
    end

    test "returns at most limit rows in all, and says it cut them", %{session: session} do
      server = start_supervised!({Latency, nil})

      result =
        trace_latency_result(
          session,
          server,
          fn ->
            for kind <- [:a, :b, :c], do: GenServer.cast(server, {kind, 0})
            GenServer.call(server, {:sync, 0})
          end,
          %{limit: 3}
        )

      assert %{rows: rows, truncated: true, notes: notes} = structured(result)
      assert [%{section: "summary"}, _, _] = rows
      assert Enum.any?(notes, &(&1 =~ ~r/Showing 3 of \d+ rows/))
    end

    test "never shows the state or message contents", %{session: session} do
      secret = "s3cr3t-call-latency"
      server = start_supervised!({Latency, secret})

      result =
        trace_latency_result(session, server, fn ->
          GenServer.call(server, {:work, 0, secret})
          GenServer.cast(server, {:bump, 0})
          send(server, {:tick, secret})
        end)

      assert %{rows: [_ | _]} = structured(result)
      refute JSON.encode!(result) =~ secret
    end

    test "stops at its event cap and says so", %{capped: capped} do
      server = start_supervised!({Latency, nil})

      result =
        trace_latency_result(capped, server, fn ->
          for _ <- 1..10, do: GenServer.call(server, {:work, 0})
        end)

      assert %{truncated: true, notes: notes} = structured(result)
      assert Enum.any?(notes, &(&1 =~ "Stopped after 5 events"))
      refute_session()
    end

    test "refuses a process that isn't a GenServer", %{session: session} do
      target = spawn_link(fn -> sink() end)

      session
      |> call_tool(:runtime_call_latency, %{process: inspect(target)})
      |> assert_tool_error(~r/isn't a GenServer/)
    end

    test "refuses a name nothing is registered as", %{session: session} do
      session
      |> call_tool(:runtime_call_latency, %{process: "NoSuchServer"})
      |> assert_tool_error(~r/No process is registered/)
    end

    test "refuses a process that has exited", %{session: session} do
      {pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      session
      |> call_tool(:runtime_call_latency, %{process: inspect(pid)})
      |> assert_tool_error(~r/No process .* is running/)
    end

    test "refuses a pid on a node it can't reach", %{session: session} do
      session
      |> call_tool(:runtime_call_latency, %{process: "<13762.0.1>"})
      |> assert_tool_error(~r/No process/)
    end

    test "waits its turn behind another trace and leaves no session behind",
         %{session: session} do
      server = start_supervised!({Latency, nil})
      target = spawn_link(fn -> sink() end)
      args = %{mode: "messages_to", process: inspect(target), window_ms: 300}
      first = Task.async(fn -> call_tool(session, :runtime_trace, args) end)
      await_session()

      session
      |> call_tool(:runtime_call_latency, %{process: inspect(server)})
      |> assert_tool_error(~r/already running/)

      Task.await(first)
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

    @tag :capture_log
    test "a crash in a linked process is a tool error", %{session: session} do
      session
      |> call_tool(:runtime_eval, %{
        code: ~S{Task.async(fn -> raise "linked" end) |> Task.await()}
      })
      |> assert_tool_error(~r/linked/)
    end

    test "stops the evaluation when its caller exits", %{session: session} do
      test_pid = :erlang.pid_to_list(self())

      code = """
      send(:erlang.list_to_pid(#{inspect(test_pid)}), {:evaluating, self()})
      Process.sleep(:infinity)
      """

      caller = spawn(fn -> Runtime.runtime_eval(%{"code" => code}, session) end)
      assert_receive {:evaluating, evaluation}, 1_000
      ref = Process.monitor(evaluation)

      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^ref, :process, ^evaluation, :killed}, 1_000
    end

    test "killing its own process is a tool error", %{session: session} do
      session
      |> call_tool(:runtime_eval, %{code: "Process.exit(self(), :kill)"})
      |> assert_tool_error(~r/killed/)
    end

    test "reloads code through the endpoint's code reloader first" do
      Phantom.Test.start(router: ReloadRouter)
      Process.register(self(), Phantom.Tools.RuntimeTest.ReloadWatcher)

      # Phoenix warns that this project has no Phoenix.CodeReloader listener.
      capture_io(:stderr, fn ->
        assert %{result: "2"} =
                 ReloadRouter
                 |> build_session()
                 |> call_tool(:runtime_eval, %{code: "1 + 1"})
                 |> structured()
      end)

      assert_received :reloaded
    end

    test "doesn't reload when the endpoint has no code reloader", %{session: session} do
      assert %{result: "2"} =
               %{session | endpoint: NotReloadingEndpoint}
               |> call_tool(:runtime_eval, %{code: "1 + 1"})
               |> structured()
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

  # Sends the next once the tracer has read the one before.
  defp send_as_read(target, message, tracer) do
    case Process.info(tracer, :message_queue_len) do
      {:message_queue_len, 0} -> send(target, message) && send_as_read(target, message, tracer)
      {:message_queue_len, _waiting} -> send_as_read(target, message, tracer)
      nil -> :ok
    end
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

  # A window long enough for the calls in it on a loaded machine.
  defp trace_latency(session, server, fun) do
    %{rows: rows} = session |> trace_latency_result(server, fun) |> structured()
    rows
  end

  # Starts the trace, waits until it's on, runs `fun`, and returns the tool's result.
  defp trace_latency_result(session, server, fun, args \\ %{}) do
    args = Map.merge(%{process: inspect(server), window_ms: 1_000}, args)
    # The window plus room for a loaded machine.
    timeout = to_timeout(second: 5)

    trace =
      Task.async(fn -> call_tool(session, :runtime_call_latency, args, timeout: timeout) end)

    await_traced(server)
    fun.()
    Task.await(trace, timeout)
  end

  # Holds the caller until the test sends it :open.
  defp gate do
    parent = self()

    spawn_link(fn ->
      receive do
        {:"$gen_call", from, :pass} ->
          send(parent, :held)
          receive do: (:open -> GenServer.reply(from, :ok))
      end
    end)
  end

  defp section(rows, name), do: Enum.find(rows, &(&1.section == name))

  defp row(rows, section, request),
    do: Enum.find(rows, &(&1.section == section and &1.request == request))

  defp await_traced(pid, tries \\ 300) do
    cond do
      Keyword.has_key?(:trace.session_info(pid), @session_name) -> :ok
      tries == 0 -> flunk("#{inspect(pid)} was never traced")
      true -> Process.sleep(10) && await_traced(pid, tries - 1)
    end
  end

  defp await_queue(pid, length, tries \\ 100) do
    cond do
      Process.info(pid, :message_queue_len) == {:message_queue_len, length} -> :ok
      tries == 0 -> flunk("#{inspect(pid)} never had #{length} queued messages")
      true -> Process.sleep(10) && await_queue(pid, length, tries - 1)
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
