defmodule Phantom.Dashboard.TablesTest do
  # The DETS and Mnesia tables in the list of the Tables page. Not async: starts nodes, which every node
  # picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @secret "a secret object"

  @moduletag :tmp_dir

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  defp text(html), do: html |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp all(view, selector) do
    for found <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector),
        do: text(found)
  end

  # The cells of the row whose first is `name`.
  defp cells(view, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("tbody tr")
    |> Enum.map(fn row -> row |> LazyHTML.query("td") |> Enum.map(&text/1) end)
    |> Enum.find(&(hd(&1) == name))
  end

  defp open_dets(name, tmp_dir, opts \\ []) do
    file = String.to_charlist(Path.join(tmp_dir, "#{:erlang.phash2(name)}.dets"))
    {:ok, ^name} = :dets.open_file(name, [file: file] ++ opts)
    name
  end

  # Its process then keeps every request, and answers none.
  defp block(node \\ node(), name) do
    server = :erpc.call(node, :dets, :info, [name, :owner])
    :ok = :erpc.call(node, :sys, :suspend, [server])
    if node == node(), do: on_exit(fn -> :sys.resume(server) end)
  end

  defp start_peer(name, tmp_dir) do
    {peer, node} = Peer.start(name)
    on_exit(fn -> Peer.stop(peer, node) end)
    dir = tmp_dir |> Path.join(to_string(name)) |> String.to_charlist()
    :ok = :erpc.call(node, Application, :put_env, [:mnesia, :dir, dir])
    :ok = :erpc.call(node, :logger, :set_primary_config, [:level, :none])
    node
  end

  defp mnesia(node, function, args \\ []), do: :erpc.call(node, :mnesia, function, args)

  defp create_table(node, table, copies) do
    {:atomic, :ok} = mnesia(node, :create_table, [table, copies])
    :ok = mnesia(node, :dirty_write, [{table, :key, @secret}])
  end

  defp start_mnesia(name, tmp_dir) do
    node = start_peer(name, tmp_dir)
    :ok = mnesia(node, :create_schema, [[node]])
    :ok = mnesia(node, :start)

    for storage <- [:ram_copies, :disc_copies, :disc_only_copies],
        do: create_table(node, :"in_#{storage}", [{storage, [node]}])

    node
  end

  defp at(node), do: "/runtime/ets?#{URI.encode_query(node: node)}"

  test "lists every kind of table together, each with its kind", %{tmp_dir: tmp_dir} do
    ours = open_dets(:dashboard_dets, tmp_dir, type: :bag)
    :ok = :dets.insert(ours, for(key <- 1..50_000, do: {key, @secret}))
    view = open("/runtime/ets")

    assert has_element?(view, "h1", "Tables")
    assert has_element?(view, "nav a[aria-current=page]", "Tables")
    refute has_element?(view, "header .seg")
    assert all(view, "thead th") == ["Table", "Kind", "Owner", "Type", "Objects", "Size"]

    assert [_, "DETS", "", "bag", "50,000", size] = cells(view, ":dashboard_dets")
    assert size =~ ~r/^[\d.]+ MB ?on disk$/
    assert [_, "ETS", ":code_server", "set", _, size] = cells(view, ":code_server")
    refute size =~ "on disk"

    # Only an ETS table opens.
    assert ":code_server" in all(view, "tbody button")
    refute ":dashboard_dets" in all(view, "tbody button")
    refute render(view) =~ @secret
  end

  test "starts with a table that doesn't answer, and keeps the others", %{tmp_dir: tmp_dir} do
    block(open_dets(:dashboard_stuck_dets, tmp_dir))
    view = open("/runtime/ets")

    assert hd(all(view, "tbody tr")) == ":dashboard_stuck_dets DETS Timed out reading the table"
    assert [_, "ETS" | _] = cells(view, ":code_server")
    refute has_element?(view, "[role=alert]")

    click(view, "th button", "Table")
    assert hd(all(view, "tbody td:first-child")) == ":dashboard_stuck_dets"
  end

  test "puts the tables of a kind together when it's sorted by kind", %{tmp_dir: tmp_dir} do
    open_dets(:dashboard_small_dets, tmp_dir)
    view = open("/runtime/ets")

    click(view, "th button", "Kind")
    assert has_element?(view, "header .meta", "kinds from A to Z")
    assert ["DETS", "ETS" | _] = view |> all("tbody td:nth-child(2)") |> Enum.dedup()

    click(view, "th button", "Kind")
    assert has_element?(view, "header .meta", "kinds from Z to A")
    assert hd(all(view, "tbody td:nth-child(2)")) == "ETS"
  end

  test "lists Mnesia's tables once, with their storage, size and copies", %{tmp_dir: tmp_dir} do
    node = start_mnesia(:dashboard_mnesia, tmp_dir)
    view = open(at(node))
    copies = to_string(node)

    assert List.last(all(view, "thead th")) == "Nodes with a copy"
    assert [_, "Mnesia memory", "", "set", "1", ram, ^copies] = cells(view, ":in_ram_copies")
    assert ram =~ ~r/^[\d.]+ KB$/
    assert [_, "Mnesia memory and disk" | _] = cells(view, ":in_disc_copies")

    assert [_, "Mnesia disk only", "", "set", "1", disk, ^copies] =
             cells(view, ":in_disc_only_copies")

    assert disk =~ ~r/^[\d.]+ KB ?on disk$/
    assert [_, "ETS", _owner, _type, _objects, _size, ""] = cells(view, ":ac_tab")
    names = all(view, "tbody td:first-child")
    assert names == Enum.uniq(names)
    refute render(view) =~ @secret

    # Those in memory are ETS tables too, which open.
    opens = all(view, "tbody button")
    assert ":in_ram_copies" in opens and ":in_disc_copies" in opens
    refute ":in_disc_only_copies" in opens

    block(node, :in_disc_only_copies)
    click(view, "header button", "Refresh")

    assert cells(view, ":in_disc_only_copies") ==
             [
               ":in_disc_only_copies",
               "Mnesia disk only",
               "",
               "set",
               "Timed out reading the table",
               copies
             ]

    assert [_, _, _, _, "1", ^ram, ^copies] = cells(view, ":in_ram_copies")

    view |> element("tbody button", ":in_disc_copies") |> render_click()
    render_async(view, @timeout)
    assert has_element?(view, "h1", ":in_disc_copies")
    assert has_element?(view, ".matrix tr:has(th) td", "memory and disk")
  end

  test "says below the list where Mnesia doesn't run or isn't there, and lists the others",
       %{tmp_dir: tmp_dir} do
    view = open("/runtime/ets")
    assert all(view, ".scroll ~ .notes li") == ["Mnesia isn't in the release on #{node()}."]
    assert [_, "ETS" | _] = cells(view, ":code_server")

    {peer, stopped} = Peer.start(:dashboard_no_mnesia)
    on_exit(fn -> Peer.stop(peer, stopped) end)
    note = "Mnesia isn't running on #{stopped}. It's never started from here."
    assert all(open(at(stopped)), ".scroll ~ .notes li") == [note]

    refute :erpc.call(stopped, Application, :started_applications, [])
           |> List.keymember?(:mnesia, 0)

    node = start_mnesia(:dashboard_some_mnesia, tmp_dir)
    view = open("/runtime/ets?node=all")
    click(view, "th button", "Kind")
    click(view, "th button", "Kind")
    assert note in all(view, ".notes li")
    assert [_, on, "Mnesia memory" | _] = cells(view, ":in_ram_copies")
    assert on == to_string(node)
  end

  test "has every node with a copy, and says when Mnesia waits for one to load a table",
       %{tmp_dir: tmp_dir} do
    [first, second] =
      for name <- [:dashboard_mnesia_1, :dashboard_mnesia_2], do: start_peer(name, tmp_dir)

    :ok = mnesia(first, :create_schema, [[first, second]])
    for node <- [first, second], do: :ok = mnesia(node, :start)
    create_table(first, :on_both, disc_copies: [first, second])

    view = open(at(first))
    assert [_, "Mnesia memory and disk", "", "set", "1", _, copies] = cells(view, ":on_both")
    assert copies == "#{first}, #{second}"

    # The second had the table last, so the first can't tell alone what's in it.
    :stopped = mnesia(first, :stop)
    :stopped = mnesia(second, :stop)
    :ok = mnesia(first, :start)
    click(view, "header button", "Refresh")

    assert cells(view, ":on_both") ==
             [":on_both", "Mnesia memory and disk", "", "set", "Not loaded yet", copies]

    refute ":on_both" in all(view, "tbody button")
  end
end
