defmodule Phantom.Dashboard.PortsTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp port({:ok, socket}) do
    {:ok, port} = :inet.port(socket)
    {socket, port}
  end

  test "lists ports and sockets with their addresses and state" do
    {_listener, tcp} = port(:gen_tcp.listen(0, ip: {127, 0, 0, 1}))
    {_listener, socket} = port(:gen_tcp.listen(0, inet_backend: :socket, ip: {127, 0, 0, 1}))
    {_socket, udp} = port(:gen_udp.open(0, ip: {127, 0, 0, 1}))
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, tcp, [])
    {:ok, client_port} = :inet.port(client)

    view = open("/runtime/ports")
    assert has_element?(view, "header .meta", "ports and sockets")
    assert has_element?(view, "tbody tr", ~r/tcp_inet\s+tcp\s+listening\s+127.0.0.1:#{tcp}/)

    assert has_element?(
             view,
             "tbody tr",
             ~r/gen_tcp_socket\s+tcp\s+listening\s+127.0.0.1:#{socket}/
           )

    assert has_element?(view, "tbody tr", ~r/udp_inet\s+udp\s+open\s+127.0.0.1:#{udp}/)

    assert has_element?(
             view,
             "tbody tr",
             ~r/tcp_inet\s+tcp\s+connected\s+127.0.0.1:#{client_port}\s+127.0.0.1:#{tcp}\s+0/
           )
  end

  test "names each port's node while it shows all of them" do
    refute has_element?(open("/runtime/ports"), "th", "Node")
    assert has_element?(open("/runtime/ports?node=all"), "th", "Node")
  end
end
