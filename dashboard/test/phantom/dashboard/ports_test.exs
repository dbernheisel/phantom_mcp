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

  describe "traffic" do
    # Alone in a host's LiveView, with a window that's long enough to send in.
    defp open_alone(runtime_opts) do
      session = %{
        "page" => Phantom.Dashboard.Ports,
        "runtime_opts" => Keyword.merge([max_rows: 10_000, max_bytes: 10_000_000], runtime_opts)
      }

      {:ok, view, _html} =
        live_isolated(build_conn(), Phantom.DashboardTest.PageLive, session: session)

      render_async(view, @timeout)
      view
    end

    defp click(view, selector, text) do
      view |> element(selector, text) |> render_click()
      render_async(view, @timeout)
    end

    # A connection whose client sends `bytes` again and again, by its client's address.
    defp busy(bytes) do
      {listener, port} = port(:gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false))
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, active: false)
      {:ok, server} = :gen_tcp.accept(listener)
      {_client, client_port} = port({:ok, client})
      data = :binary.copy("x", bytes)
      start_supervised!({Task, fn -> send_on(client, server, data) end}, id: client_port)
      "127.0.0.1:#{client_port}"
    end

    defp send_on(client, server, data) do
      :ok = :gen_tcp.send(client, data)
      {:ok, _data} = :gen_tcp.recv(server, byte_size(data))

      receive do
      after
        5 -> send_on(client, server, data)
      end
    end

    # Each row's cells, by its local address.
    defp rows(view) do
      for row <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("tbody tr") do
        row |> LazyHTML.query("td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end
    end

    defp place(view, address), do: Enum.find_index(rows(view), &(Enum.at(&1, 3) == address))

    test "isn't measured until it's asked for" do
      view = open_alone(max_window_ms: 20)
      refute has_element?(view, "th", "In/s")
      refute has_element?(view, "header .meta", "measured")
      assert has_element?(view, "header button", "Measure traffic for 20 ms")
    end

    test "shows the bytes in and out per second, the most in first" do
      address = busy(10_000)
      view = open_alone(max_window_ms: 500)
      click(view, "header button", "Measure traffic")

      assert has_element?(view, "th.num[aria-sort=descending]", "In/s")
      assert has_element?(view, "th.num", "Out/s")
      assert has_element?(view, "header .meta", "measured for 500 ms")

      # The client only sends.
      assert [_name, _type, "connected", ^address, _peer, _queue, "0 B", out] =
               Enum.at(rows(view), place(view, address))

      assert out =~ ~r/^[\d.]+ (KB|MB)$/
    end

    test "sorts by the bytes out per second, both ways" do
      [slow, fast] = [busy(100), busy(100_000)]
      view = open_alone(max_window_ms: 500)
      click(view, "header button", "Measure traffic")

      click(view, "th button", "Out/s")
      assert has_element?(view, "th[aria-sort=ascending]", "Out/s")
      assert place(view, slow) < place(view, fast)

      click(view, "th button", "Out/s")
      assert has_element?(view, "th[aria-sort=descending]", "Out/s")
      assert place(view, fast) < place(view, slow)
    end

    test "says what's first when the rows are cut" do
      for _ <- 1..3, do: {:ok, _} = :gen_udp.open(0, ip: {127, 0, 0, 1})
      view = open_alone(max_rows: 1, max_window_ms: 20)
      click(view, "header button", "Measure traffic")
      assert has_element?(view, "header .meta", "most bytes in per second first")

      for {title, said} <- [
            {"In/s", "fewest bytes in per second first"},
            {"Out/s", "fewest bytes out per second first"},
            {"Out/s", "most bytes out per second first"}
          ] do
        click(view, "th button", title)
        assert has_element?(view, "header .meta", said)
      end
    end

    test "is measured again on Refresh and on another sort, until it's stopped" do
      view = open_alone(max_window_ms: 20)
      click(view, "header button", "Measure traffic")
      click(view, "header button", "Refresh")
      assert has_element?(view, "th[aria-sort=descending]", "In/s")
      click(view, "th button", "Local")
      assert has_element?(view, "th", "In/s")

      click(view, "header button", "Stop measuring")
      refute has_element?(view, "th", "In/s")
      assert has_element?(view, "th[aria-sort=ascending]", "Local")
    end

    test "goes back to the most bytes waiting when the column it sorts by goes" do
      view = open_alone(max_window_ms: 20)
      click(view, "header button", "Measure traffic")
      click(view, "header button", "Stop measuring")
      assert has_element?(view, "th[aria-sort=descending]", "Queue")
    end

    # The rows stay until they're read without a window, and so do their headers.
    test "isn't sorted by after it's stopped" do
      for by <- ~w[input output] do
        view = open_alone(max_rows: 1, max_window_ms: 20)
        click(view, "header button", "Measure traffic")
        view |> element("header button", "Stop measuring") |> render_click()
        view |> with_target("[data-phx-component]") |> render_click("sort", %{"by" => by})

        for _ <- 1..2 do
          render_async(view, @timeout)
          assert has_element?(view, "th[aria-sort=descending]", "Queue")
          assert has_element?(view, "header .meta", "most bytes waiting first")
          view |> element("header button", "Refresh") |> render_click()
        end
      end
    end

    test "can't be measured when the host allows no window" do
      refute has_element?(open_alone(max_window_ms: 0), "header button", "Measure traffic")
    end
  end
end
