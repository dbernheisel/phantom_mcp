defmodule Phantom.Tools.Runtime.PortCollect do
  @moduledoc false

  # Reads one port or socket on the node it's open on, called over `:erpc` as
  # `Phantom.Tools.Runtime.Collect` is. Metadata only: never what's sent or
  # received, a program's arguments, or of a certificate more than its subject.

  alias Phantom.Tools.Runtime.Collect

  @options ~w[buffer recbuf sndbuf active nodelay keepalive packet]a

  # Those that mean nothing to a socket without a connection, though some
  # backends answer them.
  @stream_options ~w[nodelay keepalive packet]a

  # As :socket has them, for a socket that no process of :gen_tcp or :gen_udp wraps.
  @socket_options [
    buffer: {:otp, :rcvbuf},
    recbuf: {:socket, :rcvbuf},
    sndbuf: {:socket, :sndbuf},
    nodelay: {:tcp, :nodelay},
    keepalive: {:socket, :keepalive}
  ]

  # The parts of a subject that name an organization or a host. Others can hold
  # a person's email address or serial number.
  @subject_attributes %{
    {2, 5, 4, 3} => "CN",
    {2, 5, 4, 6} => "C",
    {2, 5, 4, 7} => "L",
    {2, 5, 4, 8} => "ST",
    {2, 5, 4, 10} => "O",
    {2, 5, 4, 11} => "OU"
  }

  @doc """
  The port or socket that `ref` names, as the only row: `#Port<0.5>`,
  `#Socket<0.1.2.3>` or a port's registered name.
  """
  def port(ref, opts) do
    rows =
      with found when found != nil <- find(ref),
           [row] <- Collect.port_row(found) do
        [detail(found, row, opts)]
      else
        _ -> []
      end

    %{rows: rows, total: length(rows), notes: []}
  end

  defp find("#Port<" <> _ = ref) do
    :erlang.list_to_port(String.to_charlist(ref))
  rescue
    ArgumentError -> nil
  end

  defp find("#Socket<" <> _ = ref),
    do: Enum.find(:socket.which_sockets(), &(Collect.socket_ref(&1) == ref))

  defp find(name), do: Enum.find(Port.list(), &named?(&1, name))

  defp named?(port, name) do
    case Port.info(port, :registered_name) do
      {:registered_name, registered} when is_atom(registered) ->
        name in [inspect(registered), Atom.to_string(registered)]

      _unnamed_or_closed ->
        false
    end
  end

  defp detail(found, row, opts) do
    asked = ask([options: fn -> options(found, row) end, tls: fn -> tls(row.owner) end], opts)

    row
    |> Map.merge(port_info(found))
    |> Map.put(:traffic, traffic(found, row))
    |> Map.merge(Map.new(asked, fn {key, answer} -> {key, ok_or_nil(answer)} end))
    |> Map.put(:unanswered, for({key, :unanswered} <- asked, do: key))
  end

  # A process answers for a socket of the `socket` backend and for a TLS one,
  # and it can be stuck. Each question gets a process of its own to wait in.
  defp ask(questions, opts) do
    questions
    |> Task.async_stream(fn {_key, question} -> answer(question) end,
      max_concurrency: length(questions),
      timeout: opts.owner_timeout,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(questions, fn
      {:ok, answer}, {key, _question} -> {key, {:ok, answer}}
      {:exit, :timeout}, {key, _question} -> {key, :unanswered}
    end)
  end

  # Who's asked can exit meanwhile.
  defp answer(question) do
    question.()
  catch
    _kind, _reason -> nil
  end

  defp ok_or_nil({:ok, value}), do: value
  defp ok_or_nil(_error), do: nil

  ## The port

  @port_items ~w[id memory links monitors monitored_by]a

  defp port_info(port) when is_port(port) do
    info = Map.new(@port_items, &{&1, port_item(port, &1)})

    %{
      info
      | links: inspected(info.links),
        monitors: info.monitors |> targets() |> inspected(),
        monitored_by: inspected(info.monitored_by)
    }
  end

  defp port_info(_socket), do: Map.new(@port_items, &{&1, nil})

  defp port_item(port, item) do
    with {^item, value} <- Port.info(port, item), do: value
  end

  # Written on their own node, as the links of `runtime_process` are.
  defp inspected(nil), do: nil
  defp inspected(terms), do: Enum.map(terms, &inspect/1)

  defp targets(nil), do: nil
  defp targets(monitors), do: Enum.map(monitors, fn {_kind, target} -> target end)

  ## Traffic

  defp traffic(port, row) when is_port(port) do
    case :inet.getstat(port) do
      {:ok, stats} ->
        %{
          received_bytes: stats[:recv_oct],
          received_packets: stats[:recv_cnt],
          largest_received: stats[:recv_max],
          average_received: stats[:recv_avg],
          sent_bytes: stats[:send_oct],
          sent_packets: stats[:send_cnt],
          largest_sent: stats[:send_max],
          average_sent: stats[:send_avg],
          pending_bytes: stats[:send_pend]
        }

      # Only a socket counts its packets.
      {:error, _reason} ->
        %{received_bytes: row.input, sent_bytes: row.output, pending_bytes: row.queue_size}
    end
  end

  defp traffic(socket, _row) do
    %{counters: counters} = :socket.info(socket)

    %{
      received_bytes: counters.read_byte,
      received_packets: counters.read_pkg,
      largest_received: counters.read_pkg_max,
      average_received: average(counters.read_byte, counters.read_pkg),
      sent_bytes: counters.write_byte,
      sent_packets: counters.write_pkg,
      largest_sent: counters.write_pkg_max,
      average_sent: average(counters.write_byte, counters.write_pkg)
    }
  end

  defp average(_bytes, 0), do: 0
  defp average(bytes, packets), do: round(bytes / packets)

  ## Options

  defp options(_port, %{type: nil}), do: nil

  defp options(socket, %{module: :socket, type: type}) do
    answers =
      for {name, option} <- @socket_options,
          name in applicable(type),
          {:ok, value} <- [:socket.getopt(socket, option)],
          do: {name, value}

    Map.new(answers)
  end

  # One by one: a backend refuses them all for one that doesn't apply, such as
  # `nodelay` on a Unix domain socket.
  defp options(found, %{type: type} = row) do
    socket = inet_socket(found, row)

    answers =
      for name <- applicable(type),
          {:ok, [{^name, value}]} <- [:inet.getopts(socket, [name])],
          do: {name, value(name, value)}

    Map.new(answers)
  end

  defp applicable(:stream), do: @options
  defp applicable(_type), do: @options -- @stream_options

  # The socket as :gen_tcp and :gen_udp gave it to its owner.
  defp inet_socket(port, _row) when is_port(port), do: port

  defp inet_socket(socket, %{module: module}) do
    %{owner: wrapper} = :socket.info(socket)
    {:"$inet", module, {wrapper, socket}}
  end

  defp value(:packet, 0), do: :raw
  defp value(_name, value), do: value

  ## TLS

  # Asked as :ssl.connection_information/1 and :ssl.peercert/1 do, which want
  # the socket that only the application has. `false` leaves out the secrets.
  defp tls(owner) do
    if tls_connection?(owner) do
      with {:ok, info} <- :ssl_gen_statem.connection_information(owner, false) do
        %{
          protocol: info[:protocol],
          cipher: cipher(info[:selected_cipher_suite]),
          peer_subject: peer_subject(:ssl_gen_statem.peer_certificate(owner))
        }
      else
        {:error, _reason} -> nil
      end
    end
  end

  defp tls_connection?(owner) do
    match?(
      {_, {:ssl_gen_statem, :init, _arity}},
      Process.info(owner, {:dictionary, :"$initial_call"})
    )
  end

  defp cipher(nil), do: nil
  defp cipher(suite), do: suite |> :ssl.suite_to_str() |> to_string()

  defp peer_subject({:ok, der}) when is_binary(der) do
    {:OTPCertificate, certificate, _algorithm, _signature} =
      :public_key.pkix_decode_cert(der, :otp)

    {:rdnSequence, names} = elem(certificate, 6)

    parts =
      for {:AttributeTypeAndValue, type, value} <- List.flatten(names),
          name = @subject_attributes[type],
          text = text(value),
          do: "#{name}=#{text}"

    Enum.join(parts, ", ")
  end

  defp peer_subject(_none), do: nil

  defp text({_encoding, value}), do: text(value)
  defp text(value) when is_binary(value), do: if(String.valid?(value), do: value)

  defp text(value) when is_list(value) do
    case value |> Enum.map(&letter/1) |> :unicode.characters_to_binary() do
      text when is_binary(text) -> text
      _unreadable -> nil
    end
  end

  defp text(_value), do: nil

  # ASN.1's wide strings have a letter past Latin-1 as its four bytes.
  defp letter({a, b, c, d}), do: :binary.decode_unsigned(<<a, b, c, d>>)
  defp letter(letter), do: letter
end
