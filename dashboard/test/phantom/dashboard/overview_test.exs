defmodule Phantom.Dashboard.OverviewTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Overview
  alias Phoenix.LiveView.AsyncResult

  # Rendered from a result, since reaching the caps would take 100 nodes.
  defp render_overview(result) do
    memory = Map.merge(%{rows: [], total: 0, truncated: false, notes: [], errors: []}, result)

    rendered_to_string(
      Overview.render(%{
        __changed__: nil,
        id: "overview",
        myself: %Phoenix.LiveComponent.CID{cid: 1},
        nodes: ["a@host"],
        selected: "all",
        memory: AsyncResult.ok(memory)
      })
    )
  end

  test "says when some nodes were left out" do
    assert render_overview(%{total: 120, truncated: true, notes: ["Showing 0 of 120 rows."]}) =~
             "Showing 0 of 120 nodes."

    refute render_overview(%{}) =~ "Showing"
  end
end
