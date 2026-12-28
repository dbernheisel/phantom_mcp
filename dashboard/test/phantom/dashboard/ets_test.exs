defmodule Phantom.Dashboard.ETSTest do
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

  test "lists the largest tables with who owns them, and never their contents", %{test: test} do
    owner =
      start_supervised!({Agent, fn -> :ets.new(test, [:named_table, :ordered_set, :public]) end})

    Process.register(owner, :dashboard_table_owner)
    rows = for number <- 1..50_000, do: {number, "a secret row"}
    :ets.insert(test, rows)

    view = open("/runtime/ets")
    row = "tbody tr:has(td:first-child code)"

    assert has_element?(
             view,
             "header .meta",
             ~r/(Top 100 of [\d,]+|[\d,]+ tables), most memory first/
           )

    assert has_element?(view, row, inspect(test))
    assert has_element?(view, row, ~r/:dashboard_table_owner\s+ordered_set\s+50,000\s+[\d.]+ MB/)
    refute render(view) =~ "a secret row"
    refute has_element?(view, "th", "Node")
  end

  test "has the label of a table's owner first", %{test: test} do
    owner =
      start_supervised!(
        {Agent,
         fn ->
           Process.set_label({:cache, "ada@example.com"})
           :ets.new(test, [:named_table, :public])
         end}
      )

    :ets.insert(test, for(number <- 1..50_000, do: {number, number}))
    view = open("/runtime/ets")
    assert has_element?(view, "tbody tr", "{:cache, *} (#{inspect(owner)})")
    refute render(view) =~ "ada@example.com"
  end

  test "names each table's node while it shows all of them" do
    view = open("/runtime/ets?node=all")
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", to_string(node()))
  end
end
