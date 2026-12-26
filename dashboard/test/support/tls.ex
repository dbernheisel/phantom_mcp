defmodule Phantom.DashboardTest.TLS do
  # Both ends of a TLS connection in this node, each with a certificate that the
  # other asked for. `sent` is what the client sends. With `nameless: true`, the
  # server's certificate has an empty subject.
  @loopback {127, 0, 0, 1}

  def connect(sent, opts \\ []) do
    key = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: key, intermediates: [], peer: key}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    server = if opts[:nameless], do: without_subject(server), else: server
    asked = [verify: :verify_peer, fail_if_no_peer_cert: true, ip: @loopback, active: false]
    {:ok, listener} = :ssl.listen(0, server ++ asked)
    {:ok, {_ip, port}} = :ssl.sockname(listener)

    accepting =
      Task.async(fn ->
        {:ok, accepted} = :ssl.transport_accept(listener)
        {:ok, socket} = :ssl.handshake(accepted)
        {:ok, _data} = :ssl.recv(socket, byte_size(sent))
        :ok = :ssl.controlling_process(socket, Process.whereis(Phantom.Dashboard.Supervisor))
      end)

    {:ok, socket} = :ssl.connect(@loopback, port, client ++ [verify: :verify_none, active: false])
    :ok = :ssl.send(socket, sent)
    :ok = Task.await(accepting)

    {:ok, address} = :ssl.sockname(socket)

    find = fn read ->
      Enum.find(Port.list(), &(match?({:name, ~c"tcp_inet"}, Port.info(&1, :name)) and read.(&1)))
    end

    {_type, private_key} = client[:key]

    %{
      client: find.(&(:inet.sockname(&1) == {:ok, address})),
      server: find.(&(:inet.peername(&1) == {:ok, address})),
      private_key: private_key
    }
  end

  # The client that gets it doesn't check who signed it.
  defp without_subject(config) do
    {type, der} = config[:key]
    {:OTPCertificate, certificate, _, _} = :public_key.pkix_decode_cert(config[:cert], :otp)
    certificate = put_elem(certificate, 6, {:rdnSequence, []})
    key = :public_key.der_decode(type, der)
    Keyword.put(config, :cert, :public_key.pkix_sign(certificate, key))
  end
end
