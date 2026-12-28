defmodule Phantom.Dashboard.SortTest do
  # ETS and Ports, sorted by their readers before the cut. Not async: starts nodes, which
  # every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer
  alias Phantom.Tools.Runtime

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  defp pick_node(view, page, node) do
    view |> element("##{page}-nodes") |> render_change(%{"node" => node})
    render_async(view, @timeout)
    assert has_element?(view, "##{page}-nodes option[selected]", node_label(node))
  end

  defp node_label("all"), do: "All nodes"
  defp node_label(node), do: node

  defp cells(view, column) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tbody td:nth-child(#{column})")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # Those without a value are last either way.
  defp assert_sorted(cells, direction, value) do
    {with_value, without} = Enum.split_while(cells, &(&1 != ""))
    assert with_value != []
    assert Enum.all?(without, &(&1 == ""))
    values = Enum.map(with_value, value)
    assert values == Enum.sort(values, direction)
  end

  # Clicks the header twice, and has `check` look at the rows after each.
  defp both_ways(view, title, column, value, check) do
    for {direction, said} <- [asc: "ascending", desc: "descending"] do
      click(view, "th button", title)
      assert has_element?(view, "th[aria-sort=#{said}]", title)
      refute has_element?(view, "th[aria-sort] ~ th[aria-sort]")
      cells = cells(view, column)
      assert length(cells) == 100
      assert_sorted(cells, direction, value)
      check.(direction)
    end
  end

  defp number(text), do: text |> String.replace(",", "") |> String.to_integer()

  defp bytes(text) do
    [number, unit] = String.split(text)
    {number, ""} = Float.parse(number)
    number * Map.fetch!(%{"B" => 1, "KB" => 1_024, "MB" => 1_024 ** 2, "GB" => 1_024 ** 3}, unit)
  end

  describe "ETS" do
    # More tables than a page has, all larger than the first by name and smaller than the
    # large one.
    setup do
      for n <- 1..110, do: table(:"dashboard_sort_#{n}", :set, 300)
      table(:dashboard_sort_large, :set, 50_000)

      start_supervised!(
        {Agent,
         fn ->
           Process.register(self(), :" dashboard_first_owner")
           table(:" dashboard_first", :bag, 0)
         end}
      )

      :ok
    end

    defp table(name, type, rows) do
      :ets.new(name, [:named_table, type])
      :ets.insert(name, for(n <- 1..rows//1, do: {n}))
    end

    defp shown?(view, name), do: inspect(name) in cells(view, 1)

    test "opens with the largest first, which its header marks" do
      view = open("/runtime/ets")
      assert has_element?(view, "th.num[aria-sort=descending]", "Size")
      assert has_element?(view, "header .meta", ~r/Top 100 of [\d,]+, largest first/)
      assert shown?(view, :dashboard_sort_large)
      refute shown?(view, :" dashboard_first")
      assert_sorted(cells(view, 6), :desc, &bytes/1)
    end

    test "sorts by each column before it cuts to 100" do
      view = open("/runtime/ets")
      text = &Function.identity/1

      for {title, column} <- [{"Table", 1}, {"Owner", 3}, {"Type", 4}] do
        both_ways(view, title, column, text, fn direction ->
          assert shown?(view, :" dashboard_first") == (direction == :asc)
        end)
      end

      for {title, column, value} <- [{"Objects", 5, &number/1}, {"Size", 6, &bytes/1}] do
        both_ways(view, title, column, value, fn direction ->
          assert shown?(view, :dashboard_sort_large) == (direction == :desc)
        end)
      end
    end

    test "says what's first" do
      view = open("/runtime/ets")

      for {title, ascending, descending} <- [
            {"Table", "names from A to Z", "names from Z to A"},
            {"Owner", "owners from A to Z", "owners from Z to A"},
            {"Type", "types from A to Z", "types from Z to A"},
            {"Kind", "kinds from A to Z", "kinds from Z to A"},
            {"Objects", "fewest objects first", "most objects first"},
            {"Size", "smallest first", "largest first"}
          ],
          said <- [ascending, descending] do
        click(view, "th button", title)
        assert has_element?(view, "header .meta", said)
      end
    end
  end

  describe "Ports" do
    # More ports than a page has.
    setup do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, active: false, recbuf: 1_024)
      {:ok, at} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, at, [])
      {:ok, _server} = :gen_tcp.accept(listener)
      {:ok, client} = :inet.port(client)
      for _ <- 1..110, do: open_udp([ip: {127, 0, 0, 1}], client)
      open_udp([inet_backend: :socket, ip: {127, 0, 0, 1}], client)
      {:ok, any} = :gen_udp.open(0, ip: {0, 0, 0, 0})
      {:ok, any} = :inet.port(any)
      %{client: "127.0.0.1:#{client}", any: "0.0.0.0:#{any}", listener: listener}
    end

    # A UDP socket can get the number of a TCP one, and then has the same address in the
    # table. It stays open until another is, so that one can't get the same number.
    defp open_udp(opts, taken) do
      {:ok, socket} = :gen_udp.open(0, opts)

      if :inet.port(socket) == {:ok, taken} do
        open_udp(opts, taken)
        :gen_udp.close(socket)
      end
    end

    # Connections with more bytes waiting than their buffers hold, as nobody reads them. Only
    # clients of the same listener are sure to have other numbers than the first one's.
    defp open_waiting(listener, count) do
      {:ok, at} = :inet.port(listener)
      opts = [active: false, sndbuf: 1_024, linger: {true, 0}]
      sent = String.duplicate("a", 1_000_000)

      for _ <- 1..count do
        {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, at, opts)
        {:ok, _server} = :gen_tcp.accept(listener)
        :ok = :gen_tcp.send(client, sent)
      end
    end

    defp address(text) do
      [_, ip, port] = Regex.run(~r/^(.+):(\d+)$/, text)
      {:ok, ip} = :inet.parse_address(String.to_charlist(ip))
      {tuple_size(ip), ip, String.to_integer(port)}
    end

    test "opens with the most bytes waiting first, which its header marks", context do
      # A whole page, so the order of those without doesn't matter.
      open_waiting(context.listener, 100)
      view = open("/runtime/ports")
      assert has_element?(view, "th.num[aria-sort=descending]", "Queue")

      assert has_element?(
               view,
               "header .meta",
               ~r/Top 100 of [\d,]+ ports and sockets, most bytes waiting first/
             )

      assert_sorted(cells(view, 6), :desc, &bytes/1)
      assert Enum.all?(cells(view, 6), &(bytes(&1) > 0))
      refute context.client in cells(view, 4)
    end

    test "sorts by each column before it cuts to 100", %{client: client, any: any} do
      view = open("/runtime/ports")
      text = &Function.identity/1

      # Those of a driver, a type and a state that few have are past the first 100.
      for {title, column} <- [{"Name", 1}, {"Type", 2}, {"State", 3}] do
        both_ways(view, title, column, text, fn direction ->
          assert client in cells(view, 4) == (direction == :asc)
        end)
      end

      both_ways(view, "Local", 4, &address/1, fn direction ->
        assert any in cells(view, 4) == (direction == :asc)
      end)

      both_ways(view, "Peer", 5, &address/1, fn _direction ->
        assert client in cells(view, 4)
      end)

      both_ways(view, "Queue", 6, &bytes/1, fn _direction -> :ok end)
    end

    test "says what's first" do
      view = open("/runtime/ports")

      for {title, ascending, descending} <- [
            {"Name", "names from A to Z", "names from Z to A"},
            {"Type", "types from A to Z", "types from Z to A"},
            {"State", "states from A to Z", "states from Z to A"},
            {"Local", "lowest local address first", "highest local address first"},
            {"Peer", "lowest peer address first", "highest peer address first"},
            {"Queue", "fewest bytes waiting first", "most bytes waiting first"}
          ],
          said <- [ascending, descending] do
        click(view, "th button", title)
        assert has_element?(view, "header .meta", said)
      end
    end

    test "keeps the sort when a port is opened and closed" do
      view = open("/runtime/ports")
      click(view, "th button", "Local")
      view |> element("tbody tr:first-child button") |> render_click()
      render_async(view, @timeout)
      click(view, "header button", "All ports")
      assert has_element?(view, "th[aria-sort=ascending]", "Local")
      assert "0.0.0.0:" <> _ = hd(cells(view, 4))
    end
  end

  # A new node loads each module when it's first called, which can take seconds on a busy
  # machine. It reads once before a page waits for it.
  defp start_peer(name) do
    {peer, other} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, other) end)
    opts = [timeout: to_timeout(minute: 1)]

    for {read, args} <- [ets: %{"kind" => "all"}, ports: %{}],
        do: {:ok, _} = :erpc.call(other, Runtime, read, [args, opts])

    other
  end

  test "stays on Refresh and on another node" do
    other = start_peer(:dashboard_sorted)

    for {page, column} <- [{"ets", 4}, {"ports", 2}] do
      view = open("/runtime/#{page}")
      click(view, "th button", "Type")
      click(view, "th button", "Type")
      click(view, "header button", "Refresh")
      assert has_element?(view, "th[aria-sort=descending]", "Type")

      for node <- [to_string(other), "all", to_string(node())] do
        pick_node(view, page, node)
        assert has_element?(view, "th[aria-sort=descending]", "Type")
        # The Node column is before it.
        column = if node == "all", do: column + 1, else: column
        assert_sorted(cells(view, column), :desc, &Function.identity/1)
      end
    end
  end

  test "by node is only for all of them, and one opens in its own order again" do
    other = start_peer(:dashboard_a_sorted)
    # The other's tables are first, and this one's when it's the other way.
    [first, last] = Enum.sort([to_string(node()), to_string(other)])

    for {page, default} <- [{"ets", "Size"}, {"ports", "Queue"}] do
      view = open("/runtime/#{page}?node=all")
      click(view, "th button", "Node")
      assert has_element?(view, "th[aria-sort=ascending]", "Node")
      assert hd(cells(view, 2)) == first
      click(view, "th button", "Node")
      assert hd(cells(view, 2)) == last

      pick_node(view, page, to_string(other))
      assert has_element?(view, "th[aria-sort=descending]", default)
      pick_node(view, page, "all")
      assert has_element?(view, "th[aria-sort=descending]", "Node")
    end
  end
end
