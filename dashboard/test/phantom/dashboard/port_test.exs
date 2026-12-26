defmodule Phantom.Dashboard.PortTest do
  # One port's page. Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.PortReader
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.TLS

  doctest PortReader

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @loopback {127, 0, 0, 1}

  defp open(path, conn \\ build_conn()) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, @timeout)
    view
  end

  defp open_port(port, node \\ node(), at \\ "/runtime") do
    ref = if is_binary(port), do: port, else: inspect(port)
    open("#{at}/ports?#{URI.encode_query(port: ref, node: node)}")
  end

  defp click(view, selector, text \\ nil) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  # Opens the listed port that has this address.
  defp pick(view, address) do
    row = view |> document() |> LazyHTML.query("tbody tr") |> Enum.find(&(text(&1) =~ address))
    [ref] = row |> LazyHTML.query("button") |> LazyHTML.attribute("phx-value-port")
    [node] = row |> LazyHTML.query("button") |> LazyHTML.attribute("phx-value-node")
    click(view, "tbody button[phx-value-port='#{ref}'][phx-value-node='#{node}']")
    {ref, node}
  end

  defp document(view), do: view |> render() |> LazyHTML.from_fragment()
  defp text(html), do: html |> LazyHTML.text() |> String.trim()

  # The cells of a row of the port's table, by its heading, or nil without it.
  defp cells(view, heading) do
    row =
      view
      |> document()
      |> LazyHTML.query(".matrix tbody tr")
      |> Enum.find(&(&1 |> LazyHTML.query("th") |> text() == heading))

    row && row |> LazyHTML.query("td") |> Enum.map(&text/1)
  end

  defp groups(view),
    do: view |> document() |> LazyHTML.query("th[scope=rowgroup]") |> Enum.map(&text/1)

  defp listen(opts \\ []) do
    {:ok, socket} = :gen_tcp.listen(0, opts ++ [ip: @loopback])
    {:ok, port} = :inet.port(socket)
    {socket, "127.0.0.1:#{port}"}
  end

  defp connect(opts \\ []) do
    {listener, _address} = listen(active: false)
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(@loopback, port, opts ++ [active: false])
    {:ok, server} = :gen_tcp.accept(listener)
    {client, server}
  end

  # A program that waits for input, under a registered name if one is given.
  defp cat(node, name \\ nil) do
    args = [Port, :open, [{:spawn_executable, System.find_executable("cat")}, [:binary]]]
    {:ok, holder} = :erpc.call(node, Agent, :start, args)
    port = Agent.get(holder, Function, :identity, [])
    if name, do: :erpc.call(node, Process, :register, [port, name])
    if node == node(), do: on_exit(fn -> Agent.stop(holder) end)
    port
  end

  defp peer(name) do
    {peer, node} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, node) end)
    node
  end

  defp suspend(pid) do
    :ok = :sys.suspend(pid)
    on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)
  end

  describe "a row on Ports opens its page" do
    test "for a port, and leads back to the list" do
      {socket, address} = listen()
      view = open("/runtime/ports")
      {ref, _node} = pick(view, address)

      assert ref == inspect(socket)
      assert_patch(view, "/runtime/ports?#{URI.encode_query(node: node(), port: ref)}")
      assert has_element?(view, "h1", ref)
      assert cells(view, "Local address") == [address]
      assert cells(view, "State") == ["listening"]
      refute has_element?(view, "#ports-nodes")

      click(view, "header button", "All ports")
      assert_patch(view, "/runtime/ports?#{URI.encode_query(node: node())}")
      assert has_element?(view, "h1", "Ports")
    end

    test "for a socket of the socket backend" do
      {_socket, address} = listen(inet_backend: :socket)
      view = open("/runtime/ports")
      assert {"#Socket<" <> _ = ref, _node} = pick(view, address)
      assert has_element?(view, "h1", ref)
      assert cells(view, "Local address") == [address]
    end

    test "on the row's own node, while all of them are listed" do
      other = peer(:dashboard_port_row)
      args = [:gen_tcp, :listen, [0, [ip: @loopback]]]
      {:ok, holder} = :erpc.call(other, Agent, :start, args)
      {:ok, socket} = Agent.get(holder, Function, :identity, [])
      {:ok, port} = :erpc.call(other, :inet, :port, [socket])

      view = open("/runtime/ports?node=all")
      {ref, node} = pick(view, "127.0.0.1:#{port}")
      assert node == to_string(other)
      assert ref == :erpc.call(other, Kernel, :inspect, [socket])
      assert_patch(view)
      assert has_element?(view, ".matrix thead th", to_string(other))
      refute has_element?(view, ".matrix thead th:nth-child(3)")
      assert cells(view, "Local address") == ["127.0.0.1:#{port}"]

      owner = :erpc.call(other, Kernel, :inspect, [holder])
      click(view, ".matrix a[href*='#{URI.encode_www_form(owner)}']", owner)
      assert has_element?(view, "h1", owner)
      assert has_element?(view, ".matrix thead th", to_string(other))
    end

    test "in a host's own LiveView too, without links to pages it doesn't have" do
      {socket, address} = listen()

      {:ok, view, _html} =
        live_isolated(build_conn(), PageLive, session: %{"page" => Phantom.Dashboard.Ports})

      render_async(view, @timeout)
      pick(view, address)
      assert has_element?(view, "h1", inspect(socket))
      assert [_, _ | _] = cells(view, "Owner") |> hd() |> String.graphemes()
      refute has_element?(view, ".matrix a")

      click(view, "header button", "All ports")
      assert has_element?(view, "h1", "Ports")
    end
  end

  describe "it shows the groups that apply" do
    test "to a TCP socket" do
      {client, server} = connect()
      :ok = :gen_tcp.send(client, "hello")
      {:ok, _hello} = :gen_tcp.recv(server, 5)
      view = open_port(client)

      assert groups(view) == ["Traffic", "Socket options", "Port"]
      assert cells(view, "Sent") == ["5 B in 1 packet"]
      assert cells(view, "Largest and average sent") == ["5 B, 5 B"]
      assert cells(view, "Received") == ["0 B in 0 packets"]
      assert cells(view, "Waiting to be sent") == ["0 B"]
      assert cells(view, "Active") == ["false"]
      assert cells(view, "No delay") == ["false"]
      assert cells(view, "Keepalive") == ["false"]
      assert cells(view, "Packet") == ["raw"]
      assert [_buffers] = cells(view, "Buffers")
      assert [_memory] = cells(view, "Memory")
      assert cells(view, "OS pid") == nil
      assert cells(view, "Registered name") == nil

      pid = URI.encode_www_form(inspect(self()))
      assert has_element?(view, ".matrix a[href*='/processes?'][href*='#{pid}']")
      assert [links] = cells(view, "Links")
      assert links =~ inspect(self())
    end

    test "to a TLS socket" do
      %{client: client, server: server} = TLS.connect("hello")
      view = open_port(client)

      assert groups(view) == ["Traffic", "Socket options", "Port", "TLS"]
      assert cells(view, "Protocol") == ["tlsv1.3"]
      assert cells(view, "Cipher") == ["TLS_AES_256_GCM_SHA384"]
      assert [subject] = cells(view, "Peer certificate")
      assert subject =~ "CN=server Peer cert"

      assert cells(open_port(server), "Peer certificate") |> hd() =~ "CN=client Peer cert"
    end

    test "to a TLS socket whose peer's certificate names nobody" do
      %{client: client} = TLS.connect("hello", nameless: true)

      assert cells(open_port(client), "Peer certificate") == [
               "A certificate, with no subject to show"
             ]
    end

    test "to a program's port" do
      port = cat(node())
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      view = open_port(port)

      assert groups(view) == ["Traffic", "Port"]
      assert cells(view, "State") == ["open"]
      assert cells(view, "OS pid") == [to_string(os_pid)]
      assert cells(view, "Received") == ["0 B"]
      assert cells(view, "Largest and average sent") == nil
      assert cells(view, "Local address") == nil
    end

    test "to a socket of the socket backend" do
      {client, _server} = connect(inet_backend: :socket)
      {:"$inet", :gen_tcp_socket, {_process, socket}} = client
      view = open_port(to_string(:socket.to_list(socket)))

      assert groups(view) == ["Traffic", "Socket options"]
      assert cells(view, "State") == ["connected"]
      assert cells(view, "Packet") == ["raw"]
      assert cells(view, "Waiting to be sent") == nil
      assert cells(view, "Links") == nil
    end
  end

  test "a port that closed says so, on opening it and on Refresh" do
    {socket, address} = listen()
    {closing, _address} = listen()
    view = open("/runtime/ports")
    :ok = :gen_tcp.close(socket)
    pick(view, address)
    assert has_element?(view, "h1", inspect(socket))
    assert cells(view, "State") == ["Not open here"]
    assert has_element?(view, "#ports p", "#{inspect(socket)} isn't open on #{node()}.")
    refute has_element?(view, "[role=alert]")

    view = open_port(closing)
    assert cells(view, "State") == ["listening"]
    :ok = :gen_tcp.close(closing)
    click(view, "header button", "Refresh")
    assert cells(view, "State") == ["Not open here"]

    for ref <- ["#Port<nope>", "#Socket<nope>", "nope"],
        do: assert(has_element?(open_port(ref), "#ports p", "#{ref} isn't open"))
  end

  test "reads when it opens and on Refresh, never on its own" do
    {client, _server} = connect()
    view = open_port(client)
    :ok = :gen_tcp.send(client, "hello")
    assert cells(view, "Sent") == ["0 B in 0 packets"]
    refute has_element?(view, "[phx-hook]")

    click(view, "header button", "Refresh")
    assert cells(view, "Sent") == ["5 B in 1 packet"]
  end

  describe "a stuck owner doesn't hang the page, which says it didn't answer" do
    test "about TLS" do
      %{client: client} = TLS.connect("hello")
      {:connected, owner} = Port.info(client, :connected)
      suspend(owner)
      view = open_port(client, node(), "/hurried")

      assert cells(view, "TLS") == ["Its owner didn't answer"]
      assert cells(view, "Protocol") == nil
      assert cells(view, "Packet") == ["raw"]
      refute has_element?(view, "[role=alert]")
    end

    test "about its options" do
      {client, _server} = connect(inet_backend: :socket)
      {:"$inet", :gen_tcp_socket, {process, socket}} = client
      suspend(process)
      view = open_port(to_string(:socket.to_list(socket)), node(), "/hurried")

      assert cells(view, "Socket options") == ["Its owner didn't answer"]
      assert cells(view, "Packet") == nil
      assert cells(view, "Sent") == ["0 B in 0 packets"]
    end
  end

  describe "on several nodes" do
    test "a host's low caps don't make an open port look closed" do
      other = peer(:dashboard_port_capped)
      cat(node(), :dashboard_cat_capped)
      cat(other, :dashboard_cat_capped)
      args = %{"port" => ":dashboard_cat_capped", "nodes" => [to_string(node())]}

      assert {:ok, %{rows: [_, _], absent: []}} =
               PortReader.on_each_node(args, max_rows: 1, max_bytes: 300)
    end

    test "a port with a registered name has a column for each" do
      other = peer(:dashboard_port_named)
      without = peer(:dashboard_port_without)
      cat(node(), :dashboard_cat)
      cat(other, :dashboard_cat)
      view = open_port(":dashboard_cat")

      nodes = view |> document() |> LazyHTML.query(".matrix thead th") |> Enum.map(&text/1)
      states = Enum.zip(nodes, cells(view, "State"))

      assert Enum.sort(states) ==
               Enum.sort([
                 {to_string(node()), "open"},
                 {to_string(other), "open"},
                 {to_string(without), "Not open here"}
               ])

      assert view |> cells("OS pid") |> Enum.count(&(&1 =~ ~r/^\d+$/)) == 2
      refute has_element?(view, "#ports p", "isn't open")
    end

    test "one that doesn't answer is named beside the others" do
      {os_pid, stuck} = Peer.start_stuck(:dashboard_port_stuck)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)
      cat(node(), :dashboard_cat_partial)

      view = open_port(":dashboard_cat_partial", node(), "/hurried")
      assert has_element?(view, "[role=alert]", "Partial: #{stuck} timed out after 1 s")
      assert cells(view, "State") == ["open", "Didn't answer"]

      view = open_port("#Port<0.5>", stuck, "/hurried")
      assert has_element?(view, "[role=alert]", "#{stuck} timed out after 1 s")
      assert cells(view, "State") == ["Didn't answer"]
      refute has_element?(view, "#ports p", "isn't open")
    end
  end

  describe "it never shows" do
    test "what is sent, a private key, or more of a certificate than its subject" do
      %{client: client, server: server, private_key: key} = TLS.connect("s3cr3t")

      for port <- [client, server] do
        html = render(open_port(port))
        refute html =~ "s3cr3t"
        refute html =~ "@example.org"
        for shown <- [Base.encode64(key), Base.encode16(key)], do: refute(html =~ shown)
      end
    end

    test "a value of a field marked redact: true that a tool sent, or gave to a program" do
      {client, server} = connect()
      :ok = :gen_tcp.send(client, "token=s3cr3t")
      {:ok, _received} = :gen_tcp.recv(server, 12)
      program = Port.open({:spawn, "cat - token=s3cr3t"}, [:binary, :stderr_to_stdout])

      for port <- [client, server, program], do: refute(render(open_port(port)) =~ "s3cr3t")
      assert cells(open_port(program), "Name") == ["cat …"]
      refute render(open("/runtime/ports")) =~ "s3cr3t"
    end
  end

  test "is only for those the host lets in" do
    {socket, _address} = listen()
    path = "/staff/runtime/ports?#{URI.encode_query(port: inspect(socket))}"
    assert build_conn() |> get(path) |> response(403)

    view = open(path, init_test_session(build_conn(), %{"staff" => "yes"}))
    assert has_element?(view, "h1", inspect(socket))
  end
end
