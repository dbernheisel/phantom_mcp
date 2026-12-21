defmodule Phantom.Tools.RuntimeDBPoolTest do
  # Tests in one module run one at a time, and no other test module starts a
  # DBConnection pool, so each test sees only the pools it starts.
  use ExUnit.Case, async: true

  defmodule Router do
    use Phantom.Router, name: "RuntimeDBPool", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_pool]
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeDBPoolCapped", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_pool], max_rows: 1
  end

  # A DBConnection connection that connects to nothing. Its state holds a
  # secret that the tool must never return.
  defmodule Stub do
    def connect(opts), do: {:ok, %{secret: Keyword.fetch!(opts, :secret)}}
    def checkout(state), do: {:ok, state}
    def ping(state), do: {:ok, state}
    def handle_status(_opts, state), do: {:idle, state}
    def disconnect(_error, _state), do: :ok
  end

  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: CappedRouter)
    secret = "s3cr3t-#{System.unique_integer([:positive])}"
    {:ok, session: build_session(Router), capped: build_session(CappedRouter), secret: secret}
  end

  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  defp start_pool(secret, size) do
    opts = [
      pool_size: size,
      secret: secret,
      backoff_type: :stop,
      # Keep queued callers waiting for the whole test.
      queue_target: to_timeout(minute: 1),
      queue_interval: to_timeout(minute: 1)
    ]

    pool = start_supervised!(DBConnection.child_spec(Stub, opts))
    eventually(fn -> metrics(pool).ready_conn_count == size end)
    pool
  end

  defp metrics(pool) do
    [metrics] = DBConnection.get_connection_metrics(pool)
    metrics
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries > 0 ->
        receive after: (10 -> eventually(fun, tries - 1))

      true ->
        flunk("condition never held")
    end
  end

  # Holds a checked-out connection while "running" a query, until killed.
  def run_query(test, _conn, _query, _params) do
    send(test, {:holding, self()})
    receive do: (:never -> :ok)
  end

  # Starts a process that checks out a connection and holds it until killed.
  defp holder(pool, query \\ "SELECT 1", params \\ []) do
    test = self()

    pid =
      spawn(fn ->
        DBConnection.run(pool, &__MODULE__.run_query(test, &1, query, params))
      end)

    assert_receive {:holding, ^pid}
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  # Starts a process that waits for a connection, and returns once it's queued.
  defp waiter(pool) do
    queued = metrics(pool).checkout_queue_length
    pid = spawn(fn -> DBConnection.run(pool, fn _conn -> :ok end) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    eventually(fn -> metrics(pool).checkout_queue_length == queued + 1 end)
    pid
  end

  defp pool_row(rows, pool), do: Enum.find(rows, &(&1.pool == inspect(pool)))

  test "lists each pool with its connection module and connection counts",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 2)

    assert %{rows: rows, truncated: false, errors: []} =
             session |> call_tool(:runtime_db_pool) |> structured()

    assert %{
             node: node,
             connection_module: "Phantom.Tools.RuntimeDBPoolTest.Stub",
             supervisor: supervisor,
             connections: 2,
             idle: 2,
             in_use: 0,
             connecting: 0,
             waiting: 0,
             longest_wait_ms: nil,
             holders: [],
             waiters: []
           } = pool_row(rows, pool)

    assert node == to_string(node())
    assert is_binary(supervisor)
  end

  test "lists who holds each connection and who waits, longest first, and where",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 1)
    holding = holder(pool)
    first = waiter(pool)
    second = waiter(pool)

    assert %{rows: rows} = session |> call_tool(:runtime_db_pool) |> structured()

    assert %{
             connections: 1,
             idle: 0,
             in_use: 1,
             waiting: 2,
             longest_wait_ms: longest,
             holders: [held],
             waiters: [waited_first, waited_second]
           } = pool_row(rows, pool)

    assert held.pid == inspect(holding)
    assert Enum.any?(held.current_stacktrace, &(&1 =~ "DBConnection.run/3"))

    assert waited_first.pid == inspect(first)
    assert waited_second.pid == inspect(second)
    assert waited_first.waited_ms >= waited_second.waited_ms
    assert longest == waited_first.waited_ms
    assert Enum.any?(waited_first.current_stacktrace, &(&1 =~ "DBConnection.run/3"))
  end

  test "with window_ms, says which holders kept their checkout through the window",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 2)
    holding = holder(pool)

    assert %{rows: rows} = session |> call_tool(:runtime_db_pool) |> structured()
    assert %{holders: [%{held_ms_at_least: nil}]} = pool_row(rows, pool)

    assert %{rows: rows} =
             session |> call_tool(:runtime_db_pool, %{window_ms: 50}) |> structured()

    assert %{holders: [%{pid: pid, held_ms_at_least: 50}]} = pool_row(rows, pool)
    assert pid == inspect(holding)
  end

  test "caps the holders and waiters it lists and says so",
       %{capped: capped, secret: secret} do
    pool = start_pool(secret, 1)
    holder(pool)
    first = waiter(pool)
    waiter(pool)

    assert %{rows: rows, truncated: true, notes: notes} =
             capped |> call_tool(:runtime_db_pool) |> structured()

    assert %{waiting: 2, waiters: [%{pid: pid}]} = pool_row(rows, pool)
    assert pid == inspect(first)
    assert Enum.any?(notes, &(&1 =~ "first 1"))
  end

  test "never returns the connections' state, query text or parameters",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 2)
    holding = holder(pool, "SELECT '#{secret}'", [secret])

    result = call_tool(session, :runtime_db_pool)

    assert %{holders: [%{pid: pid, current_stacktrace: stacktrace}]} =
             result |> structured() |> Map.fetch!(:rows) |> pool_row(pool)

    assert pid == inspect(holding)
    assert Enum.any?(stacktrace, &(&1 =~ "run_query/4"))
    refute JSON.encode!(result) =~ secret
  end

  test "answers while the pool itself doesn't", %{session: session, secret: secret} do
    pool = start_pool(secret, 1)
    holder(pool)
    waiter(pool)
    :ok = :sys.suspend(pool)

    assert %{rows: rows} = session |> call_tool(:runtime_db_pool) |> structured()
    assert %{in_use: 1, waiting: 1} = pool_row(rows, pool)
  end

  test "with no pools, returns no rows and says so", %{session: session} do
    assert %{rows: [], truncated: false, notes: [note], errors: []} =
             session |> call_tool(:runtime_db_pool) |> structured()

    assert note =~ "No DBConnection pools"
  end

  test "a node that isn't connected is a per-node error", %{session: session} do
    assert %{rows: [], errors: [%{node: "nope@nowhere", error: "not connected"}]} =
             session
             |> call_tool(:runtime_db_pool, %{nodes: ["nope@nowhere"]})
             |> structured()
  end
end
