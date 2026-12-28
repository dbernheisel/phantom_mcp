defmodule Phantom.Dashboard.ETSTableTest do
  # One table's page. Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.ETSReader
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer

  doctest ETSReader

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp open_table(ref, node \\ node()),
    do: open("/runtime/ets?#{URI.encode_query(node: node, table: ref)}")

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
  end

  defp text(html), do: html |> LazyHTML.text() |> String.trim()

  # The cells of a row of the table's page, by its heading, or nil without it.
  defp cells(view, heading) do
    row =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".matrix tbody tr")
      |> Enum.find(&(&1 |> LazyHTML.query("th") |> text() == heading))

    row && row |> LazyHTML.query("td") |> Enum.map(&text/1)
  end

  # Large enough to be among the first that the page lists.
  defp fill(table), do: :ets.insert(table, for(n <- 1..50_000, do: {n, "a secret row"}))

  defp agent(id, name, fun \\ fn -> :ok end),
    do: start_supervised!(%{id: id, start: {Agent, :start_link, [fun, [name: name]]}})

  test "a row on ETS opens its page, which leads back to the list", %{test: test} do
    fill(:ets.new(test, [:named_table, :public]))
    ref = inspect(test)
    view = open("/runtime/ets")
    click(view, "tbody button", ref)

    assert_patch(view, "/runtime/ets?#{URI.encode_query(node: node(), table: ref)}")
    assert has_element?(view, "h1", ref)
    assert cells(view, "Type") == ["set"]
    assert cells(view, "Protection") == ["public"]
    assert cells(view, "Size") == ["50,000"]
    refute render(view) =~ "a secret row"

    click(view, "header button", "All tables")
    assert_patch(view, "/runtime/ets?#{URI.encode_query(node: node())}")
    assert has_element?(view, "h1", "Tables")
  end

  test "lists the processes around it, which link to their pages", %{test: test} do
    heir = agent(:heir, :dashboard_table_heir)

    owner =
      agent(:owner, :dashboard_table_keeper, fn ->
        :ets.new(test, [:named_table, :public, {:heir, heir, nil}])
      end)

    linked = agent(:linked, :dashboard_table_linked, fn -> Process.link(owner) end)
    fixer = agent(:fixer, :dashboard_table_fixer, fn -> :ets.safe_fixtable(test, true) end)
    assert Enum.all?([linked, fixer], &Process.alive?/1)

    view = open_table(inspect(test))
    assert cells(view, "Owner") == [":dashboard_table_keeper"]
    assert cells(view, "Heir") == [":dashboard_table_heir"]
    assert cells(view, "Fixed by") == [":dashboard_table_fixer"]
    assert [links] = cells(view, "Linked to its owner")
    assert links =~ ":dashboard_table_linked"
    refute links =~ ":dashboard_table_fixer"

    click(view, ".matrix a", ":dashboard_table_heir")
    assert has_element?(view, "h1", ":dashboard_table_heir")
  end

  test "an unnamed table opens by its ID, and one without an heir says so" do
    ref = inspect(:ets.new(:dashboard_unnamed, []))
    view = open_table(ref)
    assert cells(view, "Name") == [":dashboard_unnamed"]
    assert cells(view, "Heir") == ["None"]
    assert cells(view, "Fixed by") == ["None"]
    assert [owner] = cells(view, "Owner")
    assert owner =~ inspect(self())
  end

  test "a table that's gone says so" do
    table = :ets.new(:dashboard_gone, [])
    view = open_table(inspect(table))
    assert cells(view, "State") == ["Here"]

    :ets.delete(table)
    click(view, "header button", "Refresh")
    assert cells(view, "State") == ["Not here"]
    assert has_element?(view, "#ets p", "#{inspect(table)} isn't on #{node()}.")
    refute has_element?(view, "[role=alert]")
  end

  test "a named table has a column for each node, and its processes link to their own" do
    {peer, other} = Peer.start(:dashboard_ets_named)
    on_exit(fn -> Peer.stop(peer, other) end)
    view = open_table(":ac_tab")

    assert cells(view, "State") == ["Here", "Here"]
    assert [_, _] = cells(view, "Owner")
    node = URI.encode_www_form(to_string(other))
    assert has_element?(view, ".matrix a[href*='/processes?node=#{node}&process=']")
  end

  test "opens in a host's own LiveView too, without links to pages it doesn't have", context do
    fill(:ets.new(context.test, [:named_table, :public]))

    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive, session: %{"page" => Phantom.Dashboard.ETS})

    render_async(view, @timeout)
    click(view, "tbody button", inspect(context.test))
    assert has_element?(view, "h1", inspect(context.test))
    assert [_owner] = cells(view, "Owner")
    refute has_element?(view, ".matrix a")
  end
end
