defmodule Phantom.Tools.RuntimeSortTest do
  # How the reading functions sort from code, before they cut. Not async: the
  # errors these tests log are heard by every capture_log/1 that's open.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.Collect
  alias Phantom.Tools.Runtime.ErrorBuffer

  defmodule Owner do
    use GenServer

    def start_link(table), do: GenServer.start_link(__MODULE__, table)

    @impl true
    def init({name, type, rows}) do
      :ets.new(name, [:named_table, type])
      :ets.insert(name, for(n <- 1..rows//1, do: {n}))
      {:ok, name}
    end
  end

  defmodule OwningSupervisor do
    use Supervisor

    def start_link(table), do: Supervisor.start_link(__MODULE__, table)

    @impl true
    def init({name, type, rows}) do
      :ets.new(name, [:named_table, type])
      :ets.insert(name, for(n <- 1..rows//1, do: {n}))
      Supervisor.init([], strategy: :one_for_one)
    end
  end

  defp sorted(reader, args, by, direction, opts \\ []) do
    args = Map.merge(args, %{"order_by" => by, "direction" => direction})
    {:ok, %{rows: rows}} = apply(Runtime, reader, [args, opts])
    rows
  end

  test "an unknown column is an error that names the ones there are" do
    for {reader, column, columns} <- [
          {:ets, "queue_size", "name, node, owner, type, size, memory"},
          {:ports, "memory",
           "name, node, type, state, local_address, peer_address, queue_size, input, output"},
          {:errors, "stacktrace", "why, where, node, count, last_at"}
        ] do
      assert apply(Runtime, reader, [%{"order_by" => column}]) ==
               {:error, "Can't sort by #{inspect(column)}, only by #{columns}."}
    end
  end

  describe "ets" do
    setup %{test: test} do
      [a, b, c] = for letter <- ~w[a b c], do: :"#{test} #{letter}"
      registered = start_supervised!({Owner, {a, :set, 10}}, id: a)
      Process.register(registered, :"#{test} owner")
      start_supervised!({OwningSupervisor, {b, :bag, 2_000}}, id: b)
      start_supervised!({Owner, {c, :ordered_set, 9}}, id: c)
      %{args: %{"name" => to_string(test)}}
    end

    defp letters(rows), do: Enum.map_join(rows, &(&1.name |> String.at(-2)))

    test "sorts by each column in both directions, before the cut", %{args: args} do
      # The owners are :"test …", …OwningSupervisor and …RuntimeSortTest.Owner.
      for {by, ascending} <- [
            {"name", "abc"},
            {"owner", "acb"},
            {"type", "bca"},
            {"size", "cab"},
            {"memory", nil}
          ] do
        ascending = ascending || :ets |> sorted(args, by, "asc") |> letters()
        assert {by, :ets |> sorted(args, by, "asc") |> letters()} == {by, ascending}

        assert {by, :ets |> sorted(args, by, "desc") |> letters()} ==
                 {by, String.reverse(ascending)}

        args = Map.put(args, "limit", 1)
        assert :ets |> sorted(args, by, "asc") |> letters() == String.first(ascending)
        assert :ets |> sorted(args, by, "desc") |> letters() == String.last(ascending)
      end
    end

    test "still has the most memory first unless it's told", %{args: args} do
      {:ok, %{rows: rows}} = Runtime.ets(args)
      assert rows == Enum.sort_by(rows, & &1.memory, :desc)
      assert letters(rows) =~ ~r/^b/
    end

    test "sorts by a column that a window doesn't measure", %{args: args} do
      args = Map.put(args, "window_ms", 1)
      assert :ets |> sorted(args, "name", "desc") |> letters() == "cba"
      assert [%{size_delta: 0} | _] = sorted(:ets, args, "size", "asc")
    end

    test "answers a node on 0.10.0-rc.1, which sends no direction", %{args: args} do
      opts = %{
        name: args["name"],
        order_by: :size,
        limit: 1,
        window_ms: 0,
        max_collect: 100_000
      }

      assert %{rows: [%{size: 2_000}], total: 3} = Collect.ets(opts)
    end
  end

  describe "ports" do
    @all [max_rows: 10_000, max_bytes: 10_000_000]

    # Other tests open and close ports of their own.
    defp own(rows, sockets) do
      at = for socket <- sockets, do: local(socket)

      for %{local_address: address} <- rows,
          address in at,
          do: Enum.find_index(at, &(&1 == address))
    end

    defp local(socket) do
      {:ok, {ip, port}} = :inet.sockname(socket)
      "#{:inet.ntoa(ip)}:#{port}"
    end

    test "sorts by each column in both directions" do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
      {:ok, udp} = :gen_udp.open(0, ip: {127, 0, 0, 1})
      sockets = [client, listener, udp]

      for {by, ascending} <- [
            {"name", [[0, 1], [2]]},
            {"type", [[0, 1], [2]]},
            {"state", [[0], [1], [2]]}
          ] do
        assert_order(:ports |> sorted(%{}, by, "asc", @all) |> own(sockets), ascending)

        assert_order(
          :ports |> sorted(%{}, by, "desc", @all) |> own(sockets),
          Enum.reverse(ascending)
        )
      end

      # Only the client has a peer.
      for direction <- ["asc", "desc"] do
        rows = sorted(:ports, %{}, "peer_address", direction, @all)
        assert [0 | _] = own(rows, sockets)
        {with_peer, without} = Enum.split_while(rows, & &1.peer_address)
        assert with_peer != [] and Enum.all?(without, &is_nil(&1.peer_address))
      end
    end

    # Those in the same group are in any order.
    defp assert_order(found, groups) do
      {rest, found} =
        Enum.reduce(groups, {found, []}, fn group, {rest, found} ->
          {these, rest} = Enum.split(rest, length(group))
          {rest, [Enum.sort(these) | found]}
        end)

      assert {rest, Enum.reverse(found)} == {[], groups}
    end

    test "sorts addresses by their numbers, and those without one last" do
      ascending = [
        "0.0.0.0:80",
        "9.0.0.1:80",
        "10.0.0.1:9",
        "10.0.0.1:10",
        "10.0.0.1:4000",
        "::1:22",
        "/tmp/a.sock",
        "/tmp/b:1.sock"
      ]

      rows = Enum.map(Enum.shuffle(ascending) ++ [nil], &%{local_address: &1})
      addresses = fn rows -> Enum.map(rows, & &1.local_address) end

      assert rows |> Collect.sort_rows(:local_address, :asc) |> then(addresses) ==
               ascending ++ [nil]

      assert rows |> Collect.sort_rows(:local_address, :desc) |> then(addresses) ==
               Enum.reverse(ascending) ++ [nil]
    end

    test "has the blank address of a Unix socket without a path last in both directions" do
      path = Path.join(System.tmp_dir!(), "phantom-#{System.unique_integer([:positive])}.sock")
      on_exit(fn -> File.rm(path) end)
      {:ok, listener} = :gen_tcp.listen(0, ifaddr: {:local, path})
      {:ok, client} = :gen_tcp.connect({:local, path}, 0, [])
      {:ok, server} = :gen_tcp.accept(listener)
      {:ok, tcp} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(tcp)
      {:ok, _client} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
      rows = sorted(:ports, %{}, "name", "asc", @all)
      assert %{peer_address: ""} = Enum.find(rows, &(&1.port == inspect(server)))
      assert %{local_address: ""} = Enum.find(rows, &(&1.port == inspect(client)))

      for by <- [:local_address, :peer_address], direction <- ["asc", "desc"] do
        addresses = :ports |> sorted(%{}, to_string(by), direction, @all) |> Enum.map(& &1[by])
        {with_address, without} = Enum.split_while(addresses, &(&1 not in [nil, ""]))
        assert path in with_address
        assert "" in without
        assert Enum.all?(without, &(&1 in [nil, ""]))
      end
    end

    test "has sockets without a queue last in both directions" do
      {:ok, _socket} = :gen_udp.open(0, inet_backend: :socket, ip: {127, 0, 0, 1})

      for direction <- ["asc", "desc"] do
        rows = sorted(:ports, %{}, "queue_size", direction, @all)
        {with_queue, without} = Enum.split_while(rows, & &1.queue_size)
        assert with_queue != [] and without != []
        assert Enum.all?(without, &is_nil(&1.queue_size))
      end
    end
  end

  describe "errors" do
    setup %{test: test} do
      start_supervised!({ErrorBuffer, name: test})

      capture_log(fn ->
        for {name, times, raises} <- [
              {:"#{test} a", 2, &__MODULE__.key_error/0},
              {:"#{test} b", 1, &__MODULE__.argument_error/0},
              {:"#{test} c", 3, &__MODULE__.key_error/0},
              {:"another test's", 1, &__MODULE__.key_error/0}
            ],
            _time <- 1..times,
            do: crash(name, raises)
      end)

      %{opts: [buffer: own_errors(test)]}
    end

    # The buffer hears every error on the node, also those of the tests that run at
    # the same time, which would be the latest, or take a limited read's only row.
    defp own_errors(test) do
      own = :ets.new(:"#{test} own", [:named_table])

      rows =
        Enum.filter(:ets.tab2list(test), fn
          {:counter, _counter, _max} -> true
          {_slot, %{who: who}} -> who in for(name <- ~w[a b c], do: inspect(:"#{test} #{name}"))
        end)

      :ets.insert(own, rows)
      own
    end

    def key_error, do: raise(KeyError, key: :a, term: %{})
    def argument_error, do: raise(ArgumentError, "b")

    defp crash(name, raises) do
      {:ok, pid} =
        Task.start(fn ->
          Process.register(self(), name)
          raises.()
        end)

      ref = Process.monitor(pid)
      receive do: ({:DOWN, ^ref, :process, ^pid, _reason} -> :ok)
    end

    defp who(rows), do: Enum.map_join(rows, &String.at(&1.who, -2))

    test "sorts by each column in both directions, before the cut", %{opts: opts} do
      for {by, ascending} <- [{"why", "bac"}, {"count", "bac"}, {"last_at", "abc"}] do
        assert {by, :errors |> sorted(%{}, by, "asc", opts) |> who()} == {by, ascending}

        assert {by, :errors |> sorted(%{}, by, "desc", opts) |> who()} ==
                 {by, String.reverse(ascending)}

        first = :errors |> sorted(%{"limit" => 1}, by, "asc", opts) |> who()
        assert first == String.first(ascending)
      end

      where = :errors |> sorted(%{}, "where", "asc", opts) |> Enum.map(& &1.where)
      assert where == Enum.sort(where)
      where = :errors |> sorted(%{}, "where", "desc", opts) |> Enum.map(& &1.where)
      assert where == Enum.sort(where, :desc)
    end

    test "still has the latest first unless it's told", %{opts: opts} do
      {:ok, %{rows: rows}} = Runtime.errors(%{}, opts)
      assert who(rows) == "cba"
    end
  end
end
