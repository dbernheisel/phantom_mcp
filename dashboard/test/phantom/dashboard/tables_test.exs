defmodule Phantom.Dashboard.TablesTest do
  # The DETS and Mnesia tables of the Tables page. Not async: starts nodes, which every node
  # picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Peer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @secret "a secret object"

  @moduletag :tmp_dir

  defp open(kind, path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    show(view, kind)
  end

  defp show(view, kind) do
    click(view, "header .seg button[phx-value-kind=#{String.downcase(kind)}]", kind)
    assert all(view, "header .seg button[aria-pressed=true]") == [kind]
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

  test "opens on ETS, and has a picker for each kind of table" do
    {:ok, view, _html} = live(build_conn(), "/runtime/ets")
    render_async(view, @timeout)

    assert has_element?(view, "h1", "Tables")
    assert has_element?(view, "nav a[aria-current=page]", "Tables")
    assert all(view, "header .seg button") == ["ETS", "DETS", "Mnesia"]
    assert all(view, "header .seg button[aria-pressed=true]") == ["ETS"]
    assert all(view, "thead th") == ["Table", "Owner", "Type", "Size", "Memory"]
  end

  test "lists the open DETS tables, with an error for one that doesn't answer",
       %{tmp_dir: tmp_dir} do
    fine = open_dets(:dashboard_dets, tmp_dir, type: :bag)
    :ok = :dets.insert(fine, for(key <- 1..5_000, do: {key, @secret}))
    block(open_dets(:dashboard_stuck_dets, tmp_dir))

    view = open("DETS", "/runtime/ets")
    assert all(view, "thead th") == ["Table", "Type", "Objects", "File size"]
    assert [":dashboard_dets", "bag", "5,000", size] = cells(view, ":dashboard_dets")
    assert size =~ ~r/^[\d.]+ KB$/

    assert cells(view, ":dashboard_stuck_dets") ==
             [":dashboard_stuck_dets", "", "Timed out reading the table"]

    assert has_element?(view, "header .meta", ~r/2 tables, largest file first/)
    refute has_element?(view, "[role=alert]")
    refute has_element?(view, "tbody button")
    refute render(view) =~ @secret
  end

  test "sorts each kind by its own columns", %{tmp_dir: tmp_dir} do
    for name <- [:dashboard_dets_a, :dashboard_dets_b], do: open_dets(name, tmp_dir)
    :ok = :dets.insert(:dashboard_dets_b, for(key <- 1..5_000, do: {key}))
    view = open("DETS", "/runtime/ets")
    names = fn -> all(view, "tbody td:first-child") end
    assert names.() == [":dashboard_dets_b", ":dashboard_dets_a"]

    click(view, "th button", "Table")
    assert names.() == [":dashboard_dets_a", ":dashboard_dets_b"]
    assert has_element?(view, "header .meta", "names from A to Z")
    click(view, "th button", "Objects")
    assert has_element?(view, "header .meta", "fewest objects first")

    show(view, "ETS")
    assert has_element?(view, "th[aria-sort=descending]", "Memory")
    show(view, "DETS")
    assert has_element?(view, "th[aria-sort=ascending]", "Objects")
  end

  test "says when no DETS table is open" do
    view = open("DETS", "/runtime/ets")
    assert has_element?(view, "#ets p", "No DETS tables are open.")
    refute has_element?(view, "table")
  end

  test "lists Mnesia's tables with their storage, size and copies, and marks them on ETS and DETS",
       %{tmp_dir: tmp_dir} do
    node = start_mnesia(:dashboard_mnesia, tmp_dir)
    view = open("Mnesia", at(node))
    copies = to_string(node)

    assert all(view, "thead th") == ["Table", "Storage", "Objects", "Memory", "Nodes with a copy"]
    assert [_, "memory", "1", ram, ^copies] = cells(view, ":in_ram_copies")
    assert ram =~ ~r/^[\d.]+ KB$/
    assert [_, "memory and disk", "1", _, ^copies] = cells(view, ":in_disc_copies")
    assert [_, "disk only", "1", disk, ^copies] = cells(view, ":in_disc_only_copies")
    assert disk =~ ~r/^[\d.]+ KB ?on disk$/
    refute render(view) =~ @secret

    block(node, :in_disc_only_copies)
    click(view, "header button", "Refresh")

    assert cells(view, ":in_disc_only_copies") ==
             [":in_disc_only_copies", "disk only", "Timed out reading the table", copies]

    assert [_, "memory", "1", ^ram, ^copies] = cells(view, ":in_ram_copies")

    # The first, as one that's stuck has no size to be listed by.
    show(view, "DETS")
    assert ["Mnesia table"] = all(view, "tbody td:first-child small")

    show(view, "ETS")
    assert "Mnesia table" in all(view, "tbody td:first-child small")

    {:ok, view, _html} =
      live(build_conn(), "/runtime/ets?#{URI.encode_query(node: node, table: ":in_disc_copies")}")

    render_async(view, @timeout)
    assert has_element?(view, ".matrix tr:has(th) td", "memory and disk")
  end

  test "says where Mnesia doesn't run or isn't there, and lists the others' tables",
       %{tmp_dir: tmp_dir} do
    view = open("Mnesia", "/runtime/ets")
    assert all(view, ".notes li") == ["Mnesia isn't in the release on #{node()}."]
    refute has_element?(view, "table")

    {peer, stopped} = Peer.start(:dashboard_no_mnesia)
    on_exit(fn -> Peer.stop(peer, stopped) end)
    note = "Mnesia isn't running on #{stopped}. It's never started from here."
    assert all(open("Mnesia", at(stopped)), ".notes li") == [note]

    refute :erpc.call(stopped, Application, :started_applications, [])
           |> List.keymember?(:mnesia, 0)

    node = start_mnesia(:dashboard_some_mnesia, tmp_dir)
    view = open("Mnesia", "/runtime/ets?node=all")
    assert note in all(view, ".notes li")
    assert [_, on, "memory" | _] = cells(view, ":in_ram_copies")
    assert on == to_string(node)
  end

  test "has every node with a copy, and says when Mnesia waits for one to load a table",
       %{tmp_dir: tmp_dir} do
    [first, second] =
      for name <- [:dashboard_mnesia_1, :dashboard_mnesia_2], do: start_peer(name, tmp_dir)

    :ok = mnesia(first, :create_schema, [[first, second]])
    for node <- [first, second], do: :ok = mnesia(node, :start)
    create_table(first, :on_both, disc_copies: [first, second])

    view = open("Mnesia", at(first))
    assert [_, "memory and disk", "1", _, copies] = cells(view, ":on_both")
    assert copies == "#{first}, #{second}"

    # The second had the table last, so the first can't tell alone what's in it.
    :stopped = mnesia(first, :stop)
    :stopped = mnesia(second, :stop)
    :ok = mnesia(first, :start)
    click(view, "header button", "Refresh")
    assert cells(view, ":on_both") == [":on_both", "memory and disk", "Not loaded yet", copies]
  end
end
