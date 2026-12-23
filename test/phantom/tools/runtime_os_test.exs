defmodule Phantom.Tools.RuntimeOsTest do
  # os_mon registers one set of processes per node.
  use ExUnit.Case, async: false

  alias Phantom.Tools.Runtime

  defmodule Router do
    use Phantom.Router, name: "RuntimeOs", vsn: "1.0"

    mount_runtime_tools only: [:runtime_os]
  end

  # Answers as one of os_mon's services does, repeating each request's last
  # answer, and tells the test who asked. A request without one gets no reply,
  # and `{:after, ms, answer}` replies late.
  defmodule Service do
    use GenServer

    def start_link({name, test, answers}),
      do: GenServer.start_link(__MODULE__, {name, test, answers}, name: name)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, {caller, _tag} = from, {name, test, answers}) do
      send(test, {name, request, caller, System.monotonic_time(:millisecond)})
      send(test, {:priority, name, Process.info(caller, :priority)})

      case answers do
        %{^request => [{:after, ms, answer}]} ->
          Process.send_after(self(), {:reply, from, answer}, ms)
          {:noreply, {name, test, answers}}

        %{^request => [answer]} ->
          {:reply, answer, {name, test, answers}}

        %{^request => [answer | later]} ->
          {:reply, answer, {name, test, %{answers | request => later}}}

        _ ->
          {:noreply, {name, test, answers}}
      end
    end

    @impl true
    def handle_info({:reply, from, answer}, state) do
      GenServer.reply(from, answer)
      {:noreply, state}
    end
  end

  import ExUnit.CaptureLog
  import Phantom.Test

  # cpu_sup's requests.
  @util {~c"u", true, false}
  @load_1m ~c"1"
  @load_5m ~c"5"
  @load_15m ~c"f"

  @cpu %{
    @util => [
      {[1, 0], [soft_irq: 0.5, kernel: 0.5, user: 1.0], [steal: 0.0, idle: 97.0, wait: 1.0], []},
      {[1, 0], [soft_irq: 1.0, kernel: 9.0, user: 80.04], [steal: 1.0, idle: 8.0, wait: 0.96], []}
    ],
    @load_1m => [512],
    @load_5m => [128],
    @load_15m => [0]
  }

  @memory %{
    get_system_memory_data: [
      [
        system_total_memory: 8_000,
        total_memory: 8_000,
        free_memory: 1_000,
        available_memory: 5_000,
        cached_memory: 3_000,
        buffered_memory: 500,
        total_swap: 2_000,
        free_swap: 1_500
      ]
    ]
  }

  @disks %{get_disk_data: [[{~c"/", 100, 40}, {~c"/data", 200, 90}]]}

  setup_all do
    # Mix leaves os_mon out of the code path, since Phantom doesn't list it.
    Mix.ensure_application!(:os_mon)
  end

  setup do
    Phantom.Test.start(router: Router)
    {:ok, session: build_session(Router)}
  end

  defp start_services(services) do
    children =
      for {name, answers} <- services,
          do: Supervisor.child_spec({Service, {name, self(), answers}}, id: name)

    start_supervised!(%{
      id: :os_mon_sup,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one, name: :os_mon_sup]]}
    })
  end

  defp start_os_mon do
    capture_log(fn -> {:ok, _} = Application.ensure_all_started(:os_mon) end)

    on_exit(fn ->
      capture_log(fn -> for app <- [:os_mon, :sasl], do: Application.stop(app) end)
    end)
  end

  defp read(session, args, opts \\ []) do
    {:reply, %{structuredContent: content}, _session} = Runtime.runtime_os(args, session, opts)
    content
  end

  # As in an application that doesn't list os_mon.
  defp unload_os_mon do
    ebin = :code.lib_dir(:os_mon) |> Path.join("ebin")
    Code.delete_path(ebin)
    on_exit(fn -> Code.append_path(ebin) end)

    for module <- [:cpu_sup, :memsup, :disksup] do
      :code.purge(module)
      :code.delete(module)
      refute Code.ensure_loaded?(module)
    end
  end

  describe "without os_mon running" do
    test "says how to add it when its modules aren't there", %{session: session} do
      unload_os_mon()

      assert %{structuredContent: %{rows: [], errors: [], notes: [note]}} =
               call_tool(session, :runtime_os)

      assert note =~ "Add :os_mon to extra_applications"
    end

    test "says how to add it once it's stopped, and doesn't start it", %{session: session} do
      start_os_mon()
      assert Process.whereis(:cpu_sup)
      capture_log(fn -> :ok = Application.stop(:os_mon) end)
      for module <- [:cpu_sup, :memsup, :disksup], do: assert(Code.ensure_loaded?(module))

      log =
        capture_log(fn ->
          assert %{structuredContent: %{rows: [], errors: [], truncated: false, notes: [note]}} =
                   call_tool(session, :runtime_os)

          assert note =~ "os_mon isn't running on #{node()}"
          assert note =~ "extra_applications"
        end)

      refute log =~ "OS_MON"
      refute List.keymember?(Application.started_applications(), :os_mon, 0)
    end
  end

  describe "with os_mon running" do
    # disksup reports disks that are almost full to SASL's alarm handler.
    @tag :capture_log
    test "reports this machine's CPU, memory and disks", %{session: session} do
      start_os_mon()

      assert %{structuredContent: %{rows: [row], errors: [], notes: []}} =
               call_tool(session, :runtime_os, %{window_ms: 200})

      assert row.node == to_string(node())
      assert row.cpu_count > 0
      assert row.cpu_percent >= 0 and row.cpu_percent <= 100
      assert is_float(row.load_1m) and is_float(row.load_5m) and is_float(row.load_15m)
      assert %{total_bytes: total, free_bytes: free} = row.memory
      assert total > free and free > 0
      assert %{total_bytes: disk} = Enum.find(row.disks, &(&1.mounted_on == "/"))
      assert disk > 0
      assert row.disk_count == length(row.disks)
    end

    @tag :capture_log
    test "gives no CPU use when cpu_sup restarts between the samples", %{session: session} do
      start_os_mon()

      assert_no_cpu_reading(session, fn _server ->
        :ok = Supervisor.terminate_child(:os_mon_sup, :cpu_sup)
        {:ok, _pid} = Supervisor.restart_child(:os_mon_sup, :cpu_sup)
      end)
    end

    test "doesn't call an os_mon that stopped between the samples", %{session: session} do
      # Alone, so nothing else is being read when it stops.
      only_cpu_sup = [start_memsup: false, start_disksup: false]
      Application.load(:os_mon)
      for {key, value} <- only_cpu_sup, do: Application.put_env(:os_mon, key, value)

      on_exit(fn ->
        for {key, _} <- only_cpu_sup, do: Application.put_env(:os_mon, key, true)
      end)

      start_os_mon()

      log =
        capture_log(fn ->
          assert_no_cpu_reading(session, fn _server -> :ok = Application.stop(:os_mon) end)
        end)

      refute log =~ "OS_MON"
    end

    # As cpu_sup does by itself after a measurement times out.
    @tag :capture_log
    test "gives no CPU use when cpu_sup replaces its measurement server", %{session: session} do
      start_os_mon()
      {:ok, other} = :gen_server.start_link(:cpu_sup, [], [])

      assert_no_cpu_reading(session, fn server ->
        :sys.replace_state(:cpu_sup, &put_elem(&1, 1, measurement_server(other)))
        Process.exit(server, :kill)
      end)
    end
  end

  # Runs `reset` while runtime_os waits between its two samples: once cpu_sup
  # has answered the first. A monitor held by its measurement server doesn't
  # show that, since on Linux the server also monitors code_server while its
  # first load reading loads modules.
  defp assert_no_cpu_reading(session, reset) do
    server = measurement_server(:cpu_sup)
    :ok = :sys.install(:cpu_sup, {&tell_sampled/3, self()})
    reading = Task.async(fn -> read(session, %{"window_ms" => 500}) end)
    assert_receive :sampled, 5_000
    reset.(server)

    assert %{rows: [row], notes: notes} = Task.await(reading)
    assert %{cpu_percent: nil, cpu_count: count, load_1m: load} = row
    assert count > 0 and is_float(load)
    assert "os_mon's cpu_sup on #{node()} gave no reading for cpu_percent." in notes
  end

  defp measurement_server(cpu_sup), do: cpu_sup |> :sys.get_state() |> elem(1)

  # Of cpu_sup's answers, only util's is a tuple of four.
  defp tell_sampled(test, {:out, {_cpus, _busy, _idle, _misc}, _from, _state}, _name) do
    send(test, :sampled)
    :done
  end

  defp tell_sampled(test, _event, _name), do: test

  describe "readings" do
    test "takes the CPU use from the second of two samples by one process",
         %{session: session} do
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: @disks)

      assert %{rows: [row], notes: []} = read(session, %{"window_ms" => 50})
      assert %{cpu_count: 2, cpu_percent: 90.0} = row
      assert %{load_1m: 2.0, load_5m: 0.5, load_15m: +0.0} = row

      assert_received {:cpu_sup, @util, caller, first_at}
      assert_received {:cpu_sup, @util, ^caller, second_at}
      assert second_at - first_at >= 50
      refute_received {:cpu_sup, @util, _caller, _at}
    end

    test "cuts the window to max_window_ms, the default one too", %{session: session} do
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: @disks)

      assert %{notes: [note]} = read(session, %{"window_ms" => 60_000}, max_window_ms: 1)
      assert note == "window_ms was cut to 1."

      assert_received {:cpu_sup, @util, _caller, first_at}
      assert_received {:cpu_sup, @util, _caller, second_at}
      assert second_at - first_at < 1_000

      refute "window_ms was cut to 1." in read(session, %{}, max_window_ms: 1).notes
    end

    test "gives no CPU use when the CPUs change between the samples", %{session: session} do
      [first, {_cpus, busy, idle, misc}] = @cpu[@util]
      cpu = %{@cpu | @util => [first, {[2, 1, 0], busy, idle, misc}]}
      start_services(cpu_sup: cpu, memsup: @memory, disksup: @disks)

      assert %{rows: [row], notes: [note]} = read(session, %{"window_ms" => 1})
      assert %{cpu_percent: nil, cpu_count: 2, load_1m: 2.0} = row
      assert note =~ "gave no reading for cpu_percent"
    end

    test "asks at low priority", %{session: session} do
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: @disks)
      read(session, %{"window_ms" => 1})

      for name <- [:cpu_sup, :memsup, :disksup],
          do: assert_received({:priority, ^name, {:priority, :low}})
    end

    test "reports memory, swap, and the fullest disk first", %{session: session} do
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: @disks)

      assert %{rows: [row]} = read(session, %{"window_ms" => 1})

      assert row.memory == %{
               total_bytes: 8_000,
               available_bytes: 5_000,
               free_bytes: 1_000,
               cached_bytes: 3_000,
               buffered_bytes: 500
             }

      assert row.swap == %{total_bytes: 2_000, free_bytes: 1_500}

      assert %{
               disk_count: 2,
               disks: [
                 %{mounted_on: "/data", total_bytes: 204_800, used_percent: 90},
                 %{mounted_on: "/", used_percent: 40}
               ]
             } = row
    end

    test "leaves empty what the OS doesn't report, such as swap on macOS",
         %{session: session} do
      memory = [system_total_memory: 8_000, free_memory: 1_000, available_memory: 5_000]

      start_services(
        cpu_sup: @cpu,
        memsup: %{get_system_memory_data: [memory]},
        disksup: %{get_disk_data: [[{~c"none", 0, 0}]]}
      )

      assert %{rows: [row], notes: []} = read(session, %{"window_ms" => 1})
      assert %{swap: nil, memory: %{cached_bytes: nil}, disk_count: 0, disks: []} = row
    end

    test "keeps a mount point's UTF-8 name", %{session: session} do
      mount = "/Volumes/Zoë"
      info = [[{~c"/", 1, 1}, {:binary.bin_to_list(mount), 1, 2}]]
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: %{get_disk_data: info})

      assert %{rows: [%{disks: [%{mounted_on: ^mount}, _root]}]} =
               read(session, %{"window_ms" => 1})
    end
  end

  describe "a service that doesn't answer" do
    test "leaves its fields empty when it's off in os_mon's config", %{session: session} do
      start_services(memsup: @memory, disksup: @disks)

      assert %{rows: [row], errors: [], notes: [note]} = read(session, %{"window_ms" => 1})
      assert note =~ "cpu_sup isn't running on #{node()}"
      assert %{cpu_count: nil, cpu_percent: nil, load_1m: nil} = row
      assert %{memory: %{total_bytes: 8_000}, disk_count: 2} = row
    end

    test "leaves its fields empty when it hangs, and keeps the rest", %{session: session} do
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: %{})

      assert %{rows: [row], errors: [], notes: [note]} =
               read(session, %{"window_ms" => 1}, timeout: 1_000)

      assert note =~ "disksup on #{node()} gave no reading"
      assert %{cpu_percent: 90.0, memory: %{total_bytes: 8_000}} = row
      assert %{disk_count: nil, disks: []} = row

      assert_received {:disksup, :get_disk_data, caller, _at}
      refute Process.alive?(caller)
    end

    test "has the window and half the timeout to answer", %{session: session} do
      late = fn ms -> %{get_disk_data: [{:after, ms, [{~c"/", 100, 40}]}]} end

      start_services(cpu_sup: @cpu, memsup: @memory, disksup: late.(200))

      assert %{rows: [%{disk_count: 1}], notes: []} =
               read(session, %{"window_ms" => 300}, timeout: 200)

      stop_supervised!(:os_mon_sup)
      start_services(cpu_sup: @cpu, memsup: @memory, disksup: late.(5_000))

      assert %{rows: [%{disk_count: nil, cpu_percent: 90.0}], errors: [], notes: [note]} =
               read(session, %{"window_ms" => 300}, timeout: 200)

      assert note =~ "disksup on #{node()} gave no reading"
    end

    test "doesn't take a failed first sample's since-boot average for use",
         %{session: session} do
      [_first, since_boot] = @cpu[@util]
      cpu = %{@cpu | @util => [{:error, :timeout}, since_boot]}
      start_services(cpu_sup: cpu, memsup: @memory, disksup: @disks)

      assert %{rows: [%{cpu_percent: nil, load_1m: 2.0}], notes: [note]} =
               read(session, %{"window_ms" => 1})

      assert note =~ "cpu_sup on #{node()} gave no reading"
    end
  end

  test "cuts the disks to the byte cap, keeping the fullest", %{session: session} do
    disks = for n <- 1..100, do: {~c"/mnt/disk#{n}", 1_000, n}

    start_services(
      cpu_sup: @cpu,
      memsup: @memory,
      disksup: %{get_disk_data: [disks]}
    )

    assert %{rows: [row], truncated: true, notes: notes} =
             read(session, %{"window_ms" => 1}, max_bytes: 2_000)

    assert %{disk_count: 100, disks: [%{used_percent: 100} | _] = shown} = row
    assert length(shown) < 100
    assert Enum.any?(notes, &(&1 =~ "Cut the disks to fit"))
  end
end
