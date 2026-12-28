defmodule Phantom.Tools.RuntimePortsWindowTest do
  # The bytes in and out that runtime_ports measures over a window.
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.Collect

  defmodule Router do
    use Phantom.Router, name: "RuntimePortsWindow", vsn: "1.0"

    mount_runtime_tools only: [:runtime_ports]
  end

  import Phantom.Test

  @loopback {127, 0, 0, 1}
  @measured ~w[input_delta output_delta input_per_s output_per_s]a
  # With room for the ports of the tests running at the same time.
  @all [max_rows: 10_000, max_bytes: 10_000_000]

  # Both ends of a connection that already carried bytes, more from the client.
  defp connected(opts) do
    {:ok, listener} = :gen_tcp.listen(0, opts ++ [ip: @loopback, active: false, mode: :binary])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(@loopback, port, opts ++ [active: false, mode: :binary])
    {:ok, server} = :gen_tcp.accept(listener)
    transfer(client, server, 700)
    transfer(server, client, 400)
    {client, server}
  end

  defp transfer(from, to, bytes) do
    :ok = :gen_tcp.send(from, :binary.copy("x", bytes))
    {:ok, _} = :gen_tcp.recv(to, bytes)
  end

  # Reads as a node does, and runs `during` between the first read and the second.
  defp measure(window_ms, during, opts \\ %{}) do
    opts =
      Map.merge(
        %{
          name: nil,
          order_by: :input_per_s,
          direction: :desc,
          limit: 10_000,
          window_ms: window_ms,
          max_collect: 100_000
        },
        opts
      )

    reading = Task.async(fn -> Collect.ports(opts) end)
    hold_window(reading.pid, during)
    Task.await(reading)
  end

  # The same, through the function that a node's process reads for.
  defp measure_ports(args, during) do
    reading = Task.async(fn -> Runtime.ports(args, @all) end)
    reading.pid |> monitored() |> hold_window(during)
    {:ok, %{rows: rows}} = Task.await(reading)
    rows
  end

  defp monitored(pid) do
    case Process.info(pid, :monitors) do
      {:monitors, [process: reader]} ->
        reader

      {:monitors, []} ->
        :erlang.yield()
        monitored(pid)
    end
  end

  # Suspended, it can't read again before `during` is done, however slow the machine is.
  defp hold_window(reader, during) do
    wait_until_asleep(reader)
    true = :erlang.suspend_process(reader)
    during.()
    true = :erlang.resume_process(reader)
  end

  defp wait_until_asleep(pid) do
    case Process.info(pid, :current_function) do
      {:current_function, {Process, :sleep, 1}} ->
        :ok

      {:current_function, _still_reading} ->
        :erlang.yield()
        wait_until_asleep(pid)

      nil ->
        flunk("It read only once.")
    end
  end

  defp row_of(rows, socket) do
    {:ok, {_ip, port}} = :inet.sockname(socket)
    {:ok, {_ip, peer}} = :inet.peername(socket)

    Enum.find(
      rows,
      &(&1.local_address == "127.0.0.1:#{port}" and &1.peer_address == "127.0.0.1:#{peer}")
    )
  end

  for {backend, opts} <- [inet: [], socket: [inet_backend: :socket]] do
    test "has the bytes in and out of a TCP socket of the #{backend} backend, also per second" do
      {client, server} = connected(unquote(opts))

      {took_us, %{rows: rows}} =
        :timer.tc(fn ->
          measure(300, fn ->
            transfer(client, server, 5_000)
            transfer(server, client, 2_000)
          end)
        end)

      assert %{input_delta: 2_000, output_delta: 5_000} = row = row_of(rows, client)
      assert %{input_delta: 5_000, output_delta: 2_000} = row_of(rows, server)

      # Over the time between the two reads: at least the window, and less than all of it.
      assert row.output_per_s in div(5_000 * 1_000_000, took_us)..div(5_000 * 1_000, 300)
      assert_in_delta row.output_per_s / row.input_per_s, 2.5, 0.1
    end
  end

  @tag :tmp_dir
  test "has the bytes of a file sent from a socket of the socket backend", %{tmp_dir: tmp_dir} do
    {client, server} = connected(inet_backend: :socket)
    path = Path.join(tmp_dir, "download")
    File.write!(path, :binary.copy("x", 50_000))

    %{rows: rows} =
      measure(200, fn ->
        {:ok, 50_000} = :file.sendfile(path, server)
        {:ok, _} = :gen_tcp.recv(client, 50_000)
        transfer(server, client, 100)
      end)

    assert %{output_delta: 50_100, output: 50_500} = row = row_of(rows, server)

    assert {:ok, %{rows: [%{traffic: traffic}]}} = Runtime.port(%{"port" => row.socket})
    assert %{sent_bytes: 50_500, largest_sent: largest, sent_packets: packets} = traffic
    # The file is sent in as many parts as the system takes it in.
    assert largest > 400 and packets >= 3
    assert traffic.average_sent == round(50_500 / packets)
  end

  test "has the bytes in and out of a UDP socket" do
    {:ok, from} = :gen_udp.open(0, ip: @loopback)
    {:ok, to} = :gen_udp.open(0, ip: @loopback, active: false)
    {:ok, port} = :inet.port(to)

    %{rows: rows} =
      measure(200, fn ->
        :ok = :gen_udp.send(from, @loopback, port, "12345")
        {:ok, _} = :gen_udp.recv(to, 0)
      end)

    assert %{input_delta: 0, output_delta: 5} = Enum.find(rows, &(&1.port == from))
    assert %{input_delta: 5, output_delta: 0} = Enum.find(rows, &(&1.port == to))
  end

  test "has the total bytes in and out of a socket, with a window and without" do
    for opts <- [[], [inet_backend: :socket]], args <- [%{}, %{"window_ms" => 1}] do
      {client, server} = connected(opts)
      transfer(client, server, 300)
      {:ok, %{rows: rows}} = Runtime.ports(args, @all)
      assert %{input: 400, output: 1_000} = row_of(rows, client)
      assert %{input: 1_000, output: 400} = row_of(rows, server)
    end
  end

  test "has the bytes in and out of a port that isn't a socket" do
    twice = "while read line; do echo $line$line; done"
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", twice]])
    write_twice(port, "123456")

    %{rows: rows} = measure(200, fn -> write_twice(port, "1234") end)

    assert %{input_delta: 9, output_delta: 5} = row = Enum.find(rows, &(&1.port == port))
    assert %{input: 22, output: 12} = row
  end

  defp write_twice(port, text) do
    Port.command(port, text <> "\n")
    answer = text <> text <> "\n"
    assert_receive {^port, {:data, ^answer}}, 1_000
  end

  test "leaves out what opens or closes during the window, on both backends" do
    {inet, _server} = connected([])
    {socket, _server} = connected(inet_backend: :socket)
    {stays, _server} = connected([])
    addresses = for client <- [inet, socket], do: elem(:inet.sockname(client), 1)

    %{rows: rows, total: total} =
      measure(200, fn ->
        :ok = :gen_tcp.close(inet)
        :ok = :gen_tcp.close(socket)
        {:ok, opened} = :gen_udp.open(0, ip: @loopback)
        send(self(), {:opened, opened})
      end)

    assert_received {:opened, opened}
    assert row_of(rows, stays)
    assert total == length(rows)
    refute Enum.any?(rows, &(&1.port == opened))

    for {_ip, port} <- addresses,
        do: refute(Enum.any?(rows, &(&1.local_address == "127.0.0.1:#{port}")))
  end

  test "ranks by the rate before the cut" do
    {client, server} = connected([])

    %{rows: [first]} =
      measure(200, fn -> for(_ <- 1..20, do: transfer(client, server, 100_000)) end, %{
        name: "tcp_inet",
        limit: 1
      })

    assert first == row_of([first], server)
  end

  test "ranks a busy connection above one with a larger total" do
    {idle_client, idle_server} = connected([])
    for _ <- 1..20, do: transfer(idle_client, idle_server, 100_000)
    {client, server} = connected([])

    for {by, busy, idle} <- [{"input", server, idle_server}, {"output", client, idle_client}] do
      args = %{"order_by" => by, "window_ms" => 100}
      rows = measure_ports(args, fn -> transfer(client, server, 1_000) end)
      assert place(rows, busy) < place(rows, idle)

      {:ok, %{rows: rows}} = Runtime.ports(%{"order_by" => by}, @all)
      assert place(rows, idle) < place(rows, busy)
    end
  end

  defp place(rows, socket), do: Enum.find_index(rows, &(&1 == row_of(rows, socket)))

  test "input and output are the rates to sort by with a window, and the totals without" do
    {_client, _server} = connected([])

    for by <- ~w[input output] do
      args = %{"order_by" => by, "window_ms" => 20}
      {:ok, %{rows: rows}} = Runtime.ports(args, @all)
      rates = Enum.map(rows, & &1[:"#{by}_per_s"])
      assert rates == Enum.sort(rates, :desc)

      {:ok, %{rows: rows}} = Runtime.ports(%{"order_by" => by}, @all)
      totals = Enum.map(rows, & &1[String.to_existing_atom(by)])
      assert totals == Enum.sort(totals, :desc)
    end
  end

  test "still sorts by a column that a window doesn't measure" do
    {:ok, _udp} = :gen_udp.open(0, ip: @loopback)
    args = %{"order_by" => "name", "direction" => "asc", "window_ms" => 1}
    {:ok, %{rows: rows}} = Runtime.ports(args, @all)
    names = Enum.map(rows, & &1.name)
    assert names == Enum.sort(names)
  end

  test "has no change without a window" do
    {_client, _server} = connected([])

    for args <- [%{}, %{"window_ms" => 0}] do
      {:ok, %{rows: [_ | _] = rows}} = Runtime.ports(args, @all)
      for row <- rows, key <- @measured, do: refute(is_map_key(row, key))
    end
  end

  test "a window is cut to max_window_ms, and says so" do
    assert {:ok, %{notes: notes}} = Runtime.ports(%{"window_ms" => 60_000}, max_window_ms: 5)
    assert "window_ms was cut to 5." in notes
  end

  test "a window comes on top of the time a node has to answer" do
    args = %{"window_ms" => 600}
    assert {:ok, %{rows: [_ | _], errors: []}} = Runtime.ports(args, [timeout: 500] ++ @all)
  end

  test "answers a node on 0.10.0-rc.1, which sends no window" do
    {client, _server} = connected([])
    opts = %{name: nil, order_by: :queue_size, limit: 10_000, max_collect: 100_000}
    assert %{rows: rows} = Collect.ports(opts)
    assert row = row_of(rows, client)
    refute is_map_key(row, :input_per_s)
  end

  test "the runtime_ports tool takes window_ms" do
    Phantom.Test.start(router: Router)
    {_client, _server} = connected([])

    assert %{structuredContent: %{rows: [row | _]}} =
             Router
             |> build_session()
             |> call_tool(:runtime_ports, %{window_ms: 10, order_by: "output"})

    for key <- @measured, do: assert(is_integer(row[key]))
  end
end
