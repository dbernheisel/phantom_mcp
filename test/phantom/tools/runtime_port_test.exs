defmodule Phantom.Tools.RuntimePortTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime

  defmodule Router do
    use Phantom.Router, name: "RuntimePort", vsn: "1.0"

    mount_runtime_tools only: [:runtime_port, :runtime_ports]
  end

  import Phantom.Test

  @loopback {127, 0, 0, 1}
  @secret "s3cr3t-token"

  defp read(ref, opts \\ []) do
    {:ok, %{rows: [row], errors: []}} = Runtime.port(%{"port" => ref}, opts)
    row
  end

  # With room for the ports of the tests running at the same time. One of them can have the
  # same address, since TCP and UDP number their ports apart.
  defp listed(socket) do
    {:ok, port} = :inet.port(socket)
    {:ok, %{rows: rows}} = Runtime.ports(%{}, max_rows: 10_000, max_bytes: 10_000_000)
    row = Enum.find(rows, &(ref(socket) in [&1.port, &1.socket]))
    assert row.local_address == "127.0.0.1:#{port}"
    row
  end

  defp ref({:"$inet", _module, {_server, socket}}), do: to_string(:socket.to_list(socket))
  defp ref(port), do: inspect(port)

  # A client that sent "hello" to its server, and got "hi" back.
  defp connected(opts) do
    {:ok, listener} = :gen_tcp.listen(0, ip: @loopback, active: false)
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(@loopback, port, opts ++ [active: false])
    {:ok, server} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.send(client, "hello")
    :ok = :gen_tcp.send(server, "hi")
    {:ok, ~c"hi"} = :gen_tcp.recv(client, 2)
    client
  end

  # Both ends of a TLS connection, each with a certificate that the other asked for.
  defp tls(opts \\ []) do
    key = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: key, intermediates: [], peer: key}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    server = if name = opts[:subject], do: with_subject(server, name), else: server

    asks = Keyword.get(opts, :asks_client, true)
    asked = [verify: if(asks, do: :verify_peer, else: :verify_none), fail_if_no_peer_cert: asks]
    {:ok, listener} = :ssl.listen(0, server ++ asked ++ [ip: @loopback, active: false])
    {:ok, {_ip, port}} = :ssl.sockname(listener)
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, accepted} = :ssl.transport_accept(listener)
         {:ok, socket} = :ssl.handshake(accepted)
         send(test, :shaken)
         {:ok, _data} = :ssl.recv(socket, 0)
         send(test, :received)
         Process.sleep(:infinity)
       end}
    )

    {:ok, socket} =
      :ssl.connect(@loopback, port, client ++ [verify: :verify_none, active: false])

    assert_receive :shaken
    :ok = :ssl.send(socket, @secret)
    assert_receive :received
    {:ok, {_ip, client_port}} = :ssl.sockname(socket)
    keys = for config <- [server, client], {_type, der} <- [config[:key]], do: der
    %{client: find_port(client_port, port), server: find_port(port, client_port), keys: keys}
  end

  # The client that gets it doesn't check who signed it.
  defp with_subject(config, name) do
    {type, der} = config[:key]
    {:OTPCertificate, certificate, _, _} = :public_key.pkix_decode_cert(config[:cert], :otp)
    certificate = put_elem(certificate, 6, {:rdnSequence, name})
    key = :public_key.der_decode(type, der)
    Keyword.put(config, :cert, :public_key.pkix_sign(certificate, key))
  end

  # By both ends, since Linux gives clients of different servers the same number.
  defp find_port(local, peer) do
    Enum.find(Port.list(), fn port ->
      Port.info(port, :name) == {:name, ~c"tcp_inet"} and
        :inet.sockname(port) == {:ok, {@loopback, local}} and
        :inet.peername(port) == {:ok, {@loopback, peer}}
    end)
  end

  defp owner(port), do: port |> Port.info(:connected) |> elem(1)

  defp suspend(pid) do
    :ok = :sys.suspend(pid)
    on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)
  end

  describe "a TCP socket" do
    test "has its traffic, options and port, and no OS process or TLS" do
      client = connected([])
      row = read(inspect(client))

      assert %{port: port, name: "tcp_inet", type: "stream", socket: nil} = row
      assert port == inspect(client)
      assert row.owner == inspect(self())

      assert %{
               received_bytes: 2,
               received_packets: 1,
               largest_received: 2,
               average_received: 2,
               sent_bytes: 5,
               sent_packets: 1,
               largest_sent: 5,
               average_sent: 5,
               pending_bytes: 0
             } = row.traffic

      assert %{active: false, nodelay: false, keepalive: false, packet: "raw"} = row.options
      for buffer <- [:buffer, :recbuf, :sndbuf], do: assert(row.options[buffer] > 0)

      assert row.id > 0 and row.memory > 0
      assert inspect(self()) in row.links
      assert %{monitors: [], monitored_by: [], registered_name: nil} = row
      assert %{os_pid: nil, tls: nil, unanswered: []} = row
    end

    test "names who monitors it" do
      client = connected([])
      Port.monitor(client)
      assert read(inspect(client)).monitored_by == [inspect(self())]
    end

    test "doesn't wait for its owner, which isn't asked" do
      test = self()

      owner =
        start_supervised!(
          {Agent,
           fn ->
             {:ok, socket} = :gen_tcp.listen(0, ip: @loopback)
             send(test, {:socket, socket})
             socket
           end}
        )

      assert_receive {:socket, socket}
      suspend(owner)
      assert %{options: %{active: true}, unanswered: []} = read(inspect(socket))
    end
  end

  test "a UDP socket has the options that apply to it, on both backends" do
    {:ok, default} = :gen_udp.open(0, ip: @loopback)
    {:ok, socket} = :gen_udp.open(0, inet_backend: :socket, ip: @loopback)

    for ref <- [inspect(default), listed(socket).socket] do
      assert %{type: "dgram", options: %{active: true, recbuf: _} = options} = read(ref)
      refute is_map_key(options, :nodelay)
      refute is_map_key(options, :packet)
    end
  end

  describe "a socket of the socket backend" do
    test "goes by its own name, and has no port" do
      client = connected(inet_backend: :socket)
      assert %{port: nil, socket: "#Socket<" <> _ = ref} = listed(client)
      row = read(ref)

      assert %{socket: ^ref, name: "gen_tcp_socket", port: nil} = row
      assert row.owner == inspect(self())

      assert %{
               received_bytes: 2,
               sent_bytes: 5,
               sent_packets: 1,
               largest_sent: 5,
               average_sent: 5
             } = row.traffic

      refute is_map_key(row.traffic, :pending_bytes)
      assert %{active: false, nodelay: false, keepalive: false, packet: "raw"} = row.options
      assert %{id: nil, memory: nil, links: nil, monitors: nil, os_pid: nil, tls: nil} = row
    end

    test "says that a stuck process didn't answer, and shows the rest" do
      {:"$inet", :gen_tcp_socket, {server, _socket}} =
        client = connected(inet_backend: :socket)

      ref = listed(client).socket
      suspend(server)

      {took, row} = :timer.tc(fn -> read(ref, timeout: 400) end, :millisecond)
      assert took < 400
      assert %{options: nil, unanswered: ["options"], traffic: %{sent_bytes: 5}} = row
    end

    test "opened with :socket has the options it answers itself" do
      {:ok, raw} = :socket.open(:inet, :stream, :tcp)
      :ok = :socket.bind(raw, %{family: :inet, addr: @loopback, port: 0})
      row = read(to_string(:socket.to_list(raw)))

      assert %{name: "socket", options: %{recbuf: _, nodelay: false, keepalive: false}} = row
      refute is_map_key(row.options, :active)
    end
  end

  describe "a TLS socket" do
    test "has its protocol, its cipher and the peer certificate's subject" do
      %{client: client, server: server} = tls()

      assert %{tls: tls, unanswered: []} = read(inspect(client))
      assert %{protocol: "tlsv1.3", cipher: "TLS_AES_256_GCM_SHA384"} = tls
      assert tls.peer_subject =~ "CN=server Peer cert"
      assert tls.peer_subject =~ "O=erlang"

      assert read(inspect(server)).tls.peer_subject =~ "CN=client Peer cert"
    end

    test "has no subject when the peer sent no certificate" do
      %{server: server} = tls(asks_client: false)
      assert %{protocol: "tlsv1.3", peer_subject: nil} = read(inspect(server)).tls
    end

    test "has an empty subject when the peer's certificate names nobody" do
      %{client: client} = tls(subject: [])
      assert %{protocol: "tlsv1.3", peer_subject: ""} = read(inspect(client)).tls
    end

    # As Erlang has them: a letter past Latin-1 is a tuple, and half a pair is none.
    for {what, value, subject} <- [
          {"a letter outside Latin", {:bmpString, [{0, 0, 0x65, 0xE5}, ?a]}, "CN=日a"},
          {"wider letters", {:universalString, [{0, 0, 0x65, 0xE5}]}, "CN=日"},
          {"a name it can't read", {:bmpString, [{0, 0, 0xD8, 0x3D}]}, ""}
        ] do
      test "has its group when the peer's certificate has #{what}" do
        name = [[{:AttributeTypeAndValue, {2, 5, 4, 3}, unquote(Macro.escape(value))}]]
        %{client: client} = tls(subject: name)
        assert %{protocol: "tlsv1.3", peer_subject: unquote(subject)} = read(inspect(client)).tls
      end
    end

    test "never shows what is sent, a key, or more of the certificate than its subject" do
      %{client: client, server: server, keys: keys} = tls()

      for port <- [client, server] do
        row = read(inspect(port))
        assert row.tls |> Map.keys() |> Enum.sort() == [:cipher, :peer_subject, :protocol]
        json = JSON.encode!(row)
        refute json =~ @secret
        refute json =~ "@example.org"

        for key <- keys,
            shown <- [Base.encode64(key), Base.encode16(key), inspect(key)],
            do: refute(json =~ shown)
      end
    end

    test "says that a stuck owner didn't answer, and shows the rest" do
      %{client: client} = tls()
      suspend(owner(client))

      {took, row} = :timer.tc(fn -> read(inspect(client), timeout: 400) end, :millisecond)
      assert took < 400
      assert %{tls: nil, unanswered: ["tls"], options: %{packet: "raw"}} = row
      assert row.traffic.sent_bytes > 0
    end
  end

  describe "a program's port" do
    test "has its OS process, what went through it, and no socket options" do
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
      Port.command(port, "hello")
      assert_receive {^port, {:data, "hello"}}
      {:os_pid, os_pid} = Port.info(port, :os_pid)

      assert %{os_pid: ^os_pid, options: nil, tls: nil, unanswered: [], type: nil} =
               row = read(inspect(port))

      assert row.traffic == %{received_bytes: 5, sent_bytes: 5, pending_bytes: 0}
    end

    test "names the program without its arguments, also in the list" do
      port = Port.open({:spawn, "cat - #{@secret}"}, [:binary, :stderr_to_stdout])
      ref = inspect(port)
      row = read(ref)
      assert row.name == "cat …"

      {:ok, %{rows: rows}} = Runtime.ports(%{}, max_rows: 10_000, max_bytes: 10_000_000)
      assert %{name: "cat …"} = Enum.find(rows, &(&1.port == ref))
      refute JSON.encode!([row | rows]) =~ @secret
    end

    @tag :tmp_dir
    test "has all of a path with a space in it, and never an argument", %{tmp_dir: tmp_dir} do
      [path | _] =
        paths = for dir <- ["My App", "Voilà 日本"], do: Path.join([tmp_dir, dir, "cat"])

      for path <- paths do
        File.mkdir_p!(Path.dirname(path))
        File.ln_s!(System.find_executable("cat"), path)
        opts = [:binary, :stderr_to_stdout, args: ["-", @secret]]
        port = Port.open({:spawn_executable, path}, opts)
        assert read(inspect(port)).name == path

        {:ok, %{rows: rows}} =
          Runtime.ports(%{"limit" => 500}, max_rows: 500, max_bytes: 1_000_000)

        assert path in Enum.map(rows, & &1.name)
      end

      for {command, name} <- [
            {" cat - #{@secret}", "cat …"},
            {"cat<&0 #{@secret}", "cat …"},
            {"#{tmp_dir}/Voilà/cat #{@secret}", "#{tmp_dir}/Voilà/cat …"},
            {"\"#{path}\" - #{@secret}", "\"#{Path.join(tmp_dir, "My")} …"}
          ] do
        port = Port.open({:spawn, command}, [:binary, :stderr_to_stdout])
        assert read(inspect(port)).name == name
      end
    end

    # macOS refuses such a path.
    if match?({:unix, :linux}, :os.type()) do
      @tag :tmp_dir
      test "has all of a path that isn't UTF-8", %{tmp_dir: tmp_dir} do
        dir = Path.join(tmp_dir, <<"Jos", 0xE9>>)
        # ExUnit keeps tmp_dir, and hashFiles in GitHub Actions can't read this name.
        on_exit(fn -> File.rm_rf!(dir) end)
        path = Path.join([dir, "My App", "cat"])
        File.mkdir_p!(Path.dirname(path))
        File.ln_s!(System.find_executable("cat"), path)
        port = Port.open({:spawn_executable, path}, [:binary, :stderr_to_stdout])
        assert read(inspect(port)).name == Path.join([tmp_dir, "José", "My App", "cat"])
      end
    end

    test "goes by its registered name too", %{test: test} do
      port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
      Process.register(port, test)
      ref = inspect(port)

      assert %{port: ^ref, registered_name: name} = read(inspect(test))
      assert name == inspect(test)
      assert %{port: ^ref} = read(to_string(test))

      {:ok, %{rows: rows}} = Runtime.ports(%{}, max_rows: 10_000, max_bytes: 10_000_000)
      assert %{registered_name: ^name} = Enum.find(rows, &(&1.port == ref))
    end
  end

  test "a port that closed, or never was, is an error" do
    client = connected([])
    socket = connected(inet_backend: :socket)
    refs = [inspect(client), listed(socket).socket]
    :ok = :gen_tcp.close(client)
    :ok = :gen_tcp.close(socket)

    for ref <- refs ++ ["#Port<0.99999999>", "#Port<nope>", "#Socket<nope>", "no_such_port", ""] do
      assert Runtime.port(%{"port" => ref}) == {:error, "No port or socket #{ref} is open."}
    end
  end

  test "a row over the byte cap is cut and says so, on both backends" do
    for client <- [connected([]), connected(inet_backend: :socket)] do
      row = listed(client)

      assert {:ok, %{rows: [], total: 1, truncated: true, notes: notes}} =
               Runtime.port(%{"port" => row.port || row.socket}, max_bytes: 300)

      assert "Showing 0 of 1 rows." in notes
    end
  end

  test "an ID with another node's number needs the node, and never reads a port here" do
    client = connected([])
    socket = listed(connected(inet_backend: :socket)).socket

    for ref <- [inspect(client), socket] do
      elsewhere = String.replace(ref, "<0.", "<99999.")
      assert {:error, message} = Runtime.port(%{"port" => elsewhere})
      assert message =~ "Pass its node in nodes"
      assert {:error, ^message} = Runtime.port(%{"port" => elsewhere, "nodes" => []})
    end
  end

  test "the runtime_port tool returns the same row" do
    Phantom.Test.start(router: Router)
    session = build_session(Router)
    client = connected([])

    assert %{structuredContent: %{rows: [%{traffic: %{sent_bytes: 5}}], truncated: false}} =
             call_tool(session, :runtime_port, %{port: inspect(client)})

    assert %{isError: true} = call_tool(session, :runtime_port, %{port: "#Port<0.99999999>"})
  end
end
