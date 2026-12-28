defmodule Phantom.Tools.RuntimeDistributedTest do
  use Phantom.Test.NodeCase

  alias Phantom.Test.ObanRepo
  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.MetricsBuffer

  defmodule Router do
    use Phantom.Router, name: "RuntimeDistributed", vsn: "1.0"

    mount_runtime_tools only: [
                          :runtime_memory,
                          :runtime_system,
                          :runtime_processes,
                          :runtime_supervisors,
                          :runtime_ports,
                          :runtime_port,
                          :runtime_errors,
                          :runtime_telemetry,
                          :runtime_db_stats,
                          runtime_metrics: [
                            metrics: Test.Metrics,
                            metrics_history: {Test.Metrics, :history, []}
                          ]
                        ]
  end

  defmodule ImpatientRouter do
    use Phantom.Router, name: "RuntimeImpatient", vsn: "1.0"

    mount_runtime_tools only: [:runtime_memory], timeout: 0
  end

  # An application whose only worker links to a process on `node`.
  defmodule RemoteLink do
    use Application
    use GenServer

    @impl Application
    def start(_type, node),
      do: Supervisor.start_link([{__MODULE__, node}], strategy: :one_for_one)

    def start_link(node), do: GenServer.start_link(__MODULE__, node)

    @impl GenServer
    def init(node), do: {:ok, Node.spawn_link(node, Process, :sleep, [:infinity])}
  end

  import ExUnit.CaptureLog
  import Phantom.Test

  @node1 "node1@127.0.0.1"
  @node2 "node2@127.0.0.1"

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: ImpatientRouter)
    :ok
  end

  test "collects from every connected node" do
    await_only([String.to_atom(@node1), String.to_atom(@node2)])

    assert %{structuredContent: %{rows: rows, errors: []}} =
             Router |> build_session() |> call_tool(:runtime_memory, %{nodes: ["all"]})

    nodes = rows |> Enum.map(& &1.node) |> Enum.sort()
    assert nodes == Enum.sort([to_string(node()), @node1, @node2])
  end

  # A node that a test of another file stopped stays connected until it's down.
  defp await_only(nodes) do
    for node <- Node.list() -- nodes do
      Node.monitor(node, true)
      receive do: ({:nodedown, ^node} -> :ok)
    end
  end

  test "runtime_system reads each node's own applications", %{test: app} do
    node1 = String.to_atom(@node1)
    spec = {:application, app, vsn: ~c"1.2.3", applications: [:kernel, :stdlib]}
    :ok = :erpc.call(node1, :application, :load, [spec])
    on_exit(fn -> :erpc.call(node1, Application, :unload, [app]) end)

    assert %{structuredContent: %{rows: rows, errors: []}} =
             Router |> build_session() |> call_tool(:runtime_system, %{nodes: [@node1, @node2]})

    assert [%{node: @node1} = on_node1, %{node: @node2} = on_node2] =
             Enum.sort_by(rows, & &1.node)

    assert %{version: "1.2.3"} = Enum.find(on_node1.applications, &(&1.name == to_string(app)))
    refute Enum.any?(on_node2.applications, &(&1.name == to_string(app)))
  end

  test "collects from the named nodes only" do
    assert %{structuredContent: %{rows: rows}} =
             Router
             |> build_session()
             |> call_tool(:runtime_processes, %{nodes: [@node1], limit: 3})

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.node == @node1))
  end

  test "finds a process by a part of its name on its own node, before the cut", %{test: test} do
    node1 = String.to_atom(@node1)
    {:ok, pid} = :erpc.call(node1, Agent, :start, [Map, :new, [], [name: test]])
    on_exit(fn -> :erpc.call(node1, Process, :exit, [pid, :kill]) end)

    assert %{structuredContent: %{rows: [row], truncated: false}} =
             Router
             |> build_session()
             |> call_tool(:runtime_processes, %{
               nodes: [@node1, @node2],
               name: "a part of its name on its own",
               limit: 1
             })

    assert %{node: @node1, registered_name: name} = row
    assert name == inspect(test)
  end

  test "runtime_supervisors skips a worker's link to another node", %{test: app} do
    mod = {RemoteLink, String.to_atom(@node1)}
    :ok = :application.load({:application, app, mod: mod, applications: [:kernel, :stdlib]})

    on_exit(fn ->
      capture_log(fn -> Application.stop(app) end)
      Application.unload(app)
    end)

    :ok = Application.start(app)

    assert %{structuredContent: %{rows: [%{type: "worker"}], errors: []}} =
             Router
             |> build_session()
             |> call_tool(:runtime_supervisors, %{application: to_string(app)})
  end

  test "runtime_port reads a port on the node named, however its ID is written" do
    node1 = String.to_atom(@node1)
    listener = :erpc.call(node1, Kernel, :inspect, [listen_on(node1, [])])

    {:"$inet", :gen_tcp_socket, {_server, socket}} = listen_on(node1, inet_backend: :socket)
    socket = to_string(:erpc.call(node1, :socket, :to_list, [socket]))

    session = build_session(Router)

    assert %{structuredContent: %{rows: rows}} =
             call_tool(session, :runtime_ports, %{nodes: [@node1], name: "tcp_inet"})

    from_here = Enum.map(rows, & &1.port)
    refute listener in from_here

    ref = Enum.find(from_here, &(String.replace(&1, ~r/<\d+/, "<0") == listener))
    assert ref

    for args <- [
          %{port: ref, nodes: [@node1]},
          %{port: listener, nodes: [@node1]},
          %{port: socket, nodes: [@node1]}
        ] do
      assert %{structuredContent: %{rows: [%{node: @node1, options: %{active: true}}]}} =
               call_tool(session, :runtime_port, args)
    end

    for args <- [%{port: ref}, %{port: socket}],
        do: assert(%{isError: true} = call_tool(session, :runtime_port, args))
  end

  defp listen_on(node, opts) do
    args = [0, opts ++ [ip: {127, 0, 0, 1}]]
    {:ok, holder} = :erpc.call(node, Agent, :start, [:gen_tcp, :listen, args])
    on_exit(fn -> :erpc.call(node, Agent, :stop, [holder]) end)
    {:ok, socket} = Agent.get(holder, Function, :identity, [])
    socket
  end

  test "runtime_errors listens on each named node" do
    node1 = String.to_atom(@node1)

    Task.start_link(fn ->
      await_listening(node1)
      :erpc.call(node1, :logger, :error, [~c"failed on node1"])
    end)

    assert %{structuredContent: %{rows: rows, errors: []}} =
             Router
             |> build_session()
             |> call_tool(:runtime_errors, %{nodes: [@node1, @node2], window_ms: 1_000},
               timeout: 10_000
             )

    assert [%{node: @node1, why: "logged (message not kept)"}] = rows
  end

  defp await_listening(node) do
    unless Phantom.Tools.Runtime.ErrorBuffer.Window in :erpc.call(
             node,
             :logger,
             :get_handler_ids,
             []
           ) do
      Process.sleep(5)
      await_listening(node)
    end
  end

  test "runtime_telemetry listens on each named node" do
    event = [:oban, :job, :stop]
    metadata = %{job: %{worker: "OnNode1", queue: "default"}}

    Task.start_link(fn ->
      await_handler(String.to_atom(@node1), event)

      :erpc.call(String.to_atom(@node1), :telemetry, :execute, [
        event,
        %{duration: 1_000_000, queue_time: 0},
        metadata
      ])
    end)

    assert %{structuredContent: %{rows: rows, errors: []}} =
             Router
             |> build_session()
             |> call_tool(
               :runtime_telemetry,
               %{nodes: [@node1, @node2], show: "oban", window_ms: 1_000},
               timeout: 10_000
             )

    assert [%{node: @node1, name: "OnNode1 (default)", count: 1}] = rows
  end

  @tag :tmp_dir
  test "runtime_db_stats asks each named node's own repo", %{tmp_dir: tmp_dir} do
    repo = [database: Path.join(tmp_dir, "stats.db"), pool_size: 1, log: false]
    held = :erpc.call(String.to_atom(@node1), ObanRepo, :start_held, [repo, []])
    on_exit(fn -> ObanRepo.stop_held(held) end)

    assert %{structuredContent: %{rows: [row], errors: [], notes: [note]}} =
             Router
             |> build_session()
             |> call_tool(:runtime_db_stats, %{show: "integrity_check", nodes: [@node1, @node2]})

    assert %{"message" => "ok", node: @node1, repo: "Phantom.Test.ObanRepo"} = row
    assert note == "No Ecto SQL repo is running on #{@node2}."
  end

  test "runtime_metrics asks each named node for its metrics and history" do
    assert %{structuredContent: %{rows: rows, errors: [], notes: notes}} =
             Router
             |> build_session()
             |> call_tool(:runtime_metrics, %{nodes: [@node1, @node2]}, timeout: 10_000)

    assert [
             %{node: @node1, label: @node1, source: "history"},
             %{node: @node2, label: @node2, source: "history"}
           ] = Enum.sort_by(rows, & &1.node)

    for node <- [@node1, @node2],
        do: assert(Enum.any?(notes, &(&1 =~ "MetricsBuffer runs on #{node}")))
  end

  test "runtime_metrics reads each node's own MetricsBuffer, and names the nodes without one",
       %{test: buffer} do
    node1 = String.to_atom(@node1)
    opts = [name: buffer, metrics: Test.Metrics]
    {:ok, pid} = :erpc.call(node1, GenServer, :start, [MetricsBuffer, opts, [name: buffer]])
    on_exit(fn -> GenServer.stop(pid) end)
    event = [[:runtime_metrics_test, :node], %{count: 1}, %{from: "node1"}]
    :ok = :erpc.call(node1, :telemetry, :execute, event)

    assert {:ok, %{rows: [row], errors: [], notes: [note]}} =
             Runtime.metrics(%{"nodes" => [@node1, @node2]},
               metrics: Test.Metrics,
               metrics_buffer: buffer
             )

    assert %{node: @node1, source: "buffer", tags: %{"from" => "node1"}, count: 1} = row
    assert note =~ "No #{inspect(buffer)} runs on #{@node2}"
  end

  defp await_handler(node, event) do
    if :erpc.call(node, :telemetry, :list_handlers, [event]) == [] do
      Process.sleep(5)
      await_handler(node, event)
    end
  end

  test "a node that doesn't answer in time is a per-node error, not a failed call" do
    assert %{structuredContent: %{errors: errors}} =
             ImpatientRouter
             |> build_session()
             |> call_tool(:runtime_memory, %{nodes: [@node1, @node2]})

    assert [%{node: @node1, error: "timeout"}, %{node: @node2, error: "timeout"}] =
             Enum.sort_by(errors, & &1.node)
  end
end
