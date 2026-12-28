defmodule Phantom.Tools.RuntimeDBPoolTest do
  # Tests in one group run one at a time, and only this group starts
  # DBConnection pools, so each test sees only the pools it starts.
  use ExUnit.Case, async: true, group: :db_pools

  defmodule Router do
    use Phantom.Router, name: "RuntimeDBPool", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_pool]
  end

  defmodule CappedRouter do
    use Phantom.Router, name: "RuntimeDBPoolCapped", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_pool], max_rows: 1
  end

  defmodule QuickRouter do
    use Phantom.Router, name: "RuntimeDBPoolQuick", vsn: "1.0"

    mount_runtime_tools only: [:runtime_db_pool], timeout: 1_000
  end

  # A DBConnection connection that connects to nothing. Its state holds a
  # secret that the tool must never return. `:unconnected` maps a pool index
  # to a connection that never connects: `:block` stays in connect, `:refuse`
  # fails and waits to retry.
  defmodule Stub do
    def connect(opts) do
      case opts[:unconnected][opts[:pool_index]] do
        nil -> {:ok, %{secret: Keyword.fetch!(opts, :secret)}}
        :block -> receive do: (:never -> :ok)
        :refuse -> {:error, %DBConnection.ConnectionError{message: "refused"}}
      end
    end

    def checkout(state), do: {:ok, state}
    def ping(state), do: {:ok, state}
    def handle_status(_opts, state), do: {:idle, state}
    def disconnect(_error, _state), do: :ok
  end

  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: CappedRouter)
    Phantom.Test.start(router: QuickRouter)
    secret = "s3cr3t-#{System.unique_integer([:positive])}"

    {:ok,
     session: build_session(Router),
     capped: build_session(CappedRouter),
     quick: build_session(QuickRouter),
     secret: secret}
  end

  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  defp start_pool(secret, size, opts \\ []) do
    {connected, opts} = Keyword.pop(opts, :connected, size)

    opts =
      [
        pool_size: size,
        secret: secret,
        backoff_type: :stop,
        # Keep queued callers waiting for the whole test.
        queue_target: to_timeout(minute: 1),
        queue_interval: to_timeout(minute: 1),
        # An idle ping takes its connection out of the counts for a moment.
        idle_interval: to_timeout(minute: 1)
      ]
      |> Keyword.merge(opts)

    pool = start_supervised!(DBConnection.child_spec(Stub, opts), id: make_ref())
    eventually(fn -> metrics(pool).ready_conn_count == connected end)
    pool
  end

  # The supervisor DBConnection starts a pool's connections under.
  defp pool_supervisor(pool) do
    DBConnection.ConnectionPool.Supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.find_value(fn {_, supervisor, _, _} ->
      children = Supervisor.which_children(supervisor)
      if Enum.any?(children, &match?({{_, ^pool, _}, _, _, _}, &1)), do: supervisor
    end)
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

    # The pool queues by millisecond, and those of the same one in any order.
    now = System.monotonic_time(:millisecond)
    eventually(fn -> System.monotonic_time(:millisecond) > now end)
    pid
  end

  # Starts `count` processes that wait for a connection, and returns once all
  # are queued.
  defp waiters(pool, count) do
    queued = metrics(pool).checkout_queue_length

    for _ <- 1..count do
      pid = spawn(fn -> DBConnection.run(pool, fn _conn -> :ok end) end)
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    eventually(fn -> metrics(pool).checkout_queue_length == queued + count end)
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
             unconnected: 0,
             waiting: 0,
             longest_wait_ms: nil,
             holders: [],
             waiters: []
           } = pool_row(rows, pool)

    assert node == to_string(node())
    assert is_binary(supervisor)
  end

  @tag :capture_log
  test "counts connections that haven't connected: connecting or waiting to retry",
       %{session: session, secret: secret} do
    pool =
      start_pool(secret, 3,
        connected: 1,
        unconnected: %{2 => :block, 3 => :refuse},
        backoff_type: :exp,
        backoff_min: to_timeout(minute: 1),
        backoff_max: to_timeout(minute: 1)
      )

    assert %{rows: rows} = session |> call_tool(:runtime_db_pool) |> structured()
    assert %{connections: 3, idle: 1, in_use: 0, unconnected: 2} = pool_row(rows, pool)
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
    assert Enum.any?(notes, &(&1 =~ "at most 1"))
  end

  test "keeps an exhausted pool's row within the byte cap by cutting its waiters",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 1)
    holder(pool)
    # About 500 bytes each with its stacktrace: past the default 50_000.
    waiters(pool, 150)

    assert %{rows: rows, truncated: true, notes: notes} =
             session |> call_tool(:runtime_db_pool) |> structured()

    assert %{waiting: 150, longest_wait_ms: longest, holders: [_], waiters: listed} =
             pool_row(rows, pool)

    assert is_integer(longest)
    assert length(listed) in 1..149
    assert Enum.any?(notes, &(&1 =~ "to fit"))
  end

  test "cuts lists only when the rows together pass the byte cap",
       %{session: session, secret: secret} do
    pool = start_pool(secret, 1)
    holder(pool)
    waiters(pool, 20)
    for _ <- 1..19, do: start_pool(secret, 1)

    assert %{rows: rows, truncated: false} =
             session |> call_tool(:runtime_db_pool) |> structured()

    assert length(rows) == 20
    assert %{waiting: 20, holders: [_], waiters: listed} = pool_row(rows, pool)
    assert length(listed) == 20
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

  test "answers while pools' supervisors don't, within the node's timeout",
       %{quick: quick, secret: secret} do
    pools = for _ <- 1..2, do: start_pool(secret, 2)
    Enum.each(pools, &holder/1)

    # Found before any is suspended: finding one lists them all.
    for supervisor <- Enum.map(pools, &pool_supervisor/1) do
      :ok = :sys.suspend(supervisor)
      on_exit(fn -> if Process.alive?(supervisor), do: :sys.resume(supervisor) end)
    end

    # Each supervisor alone could take the whole of the node's one second.
    result = call_tool(quick, :runtime_db_pool, %{}, timeout: to_timeout(second: 5))
    assert %{rows: rows, notes: notes, errors: []} = structured(result)

    for pool <- pools do
      assert %{connections: 2, idle: 1, in_use: 1, unconnected: nil} = pool_row(rows, pool)
    end

    assert Enum.any?(notes, &(&1 =~ "timed out listing children"))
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
