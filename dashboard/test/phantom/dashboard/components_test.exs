defmodule Phantom.Dashboard.ComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Components

  doctest Phantom.Dashboard.Components

  describe "sidebar" do
    setup do
      pages = [
        %{path: "memory", title: "Memory", group: "Node"},
        %{path: "os", title: "OS", group: "Node", unavailable: "Start os_mon to see it."},
        %{path: "ets", title: "ETS", group: "Processes"}
      ]

      html =
        render_component(&Components.sidebar/1, pages: pages, current: "ets", base_path: "/rt")

      %{pages: pages, sidebar: LazyHTML.from_fragment(html)}
    end

    test "links each group's pages and marks the current one", %{sidebar: sidebar} do
      assert sidebar |> LazyHTML.query("h2") |> Enum.map(&LazyHTML.text/1) == ~w[Node Processes]

      assert sidebar |> LazyHTML.query("a") |> LazyHTML.attribute("href") ==
               ~w[/rt/memory /rt/ets]

      assert sidebar |> LazyHTML.query("a[aria-current=page]") |> LazyHTML.text() =~ "ETS"
    end

    test "keeps the node picked in its links", %{pages: pages} do
      html =
        render_component(&Components.sidebar/1,
          pages: pages,
          current: "ets",
          base_path: "/rt",
          node: "a@host"
        )

      assert html |> LazyHTML.from_fragment() |> LazyHTML.query("a") |> LazyHTML.attribute("href") ==
               ["/rt/memory?node=a%40host", "/rt/ets?node=a%40host"]
    end

    test "says in a popover why a page is unavailable", %{sidebar: sidebar} do
      button = LazyHTML.query(sidebar, "button")
      assert LazyHTML.text(button) =~ "OS"

      [popover] = LazyHTML.attribute(button, "popovertarget")

      assert sidebar |> LazyHTML.query("##{popover}[popover]") |> LazyHTML.text() =~
               "Start os_mon"
    end

    test "has a page picker for narrow screens", %{sidebar: sidebar} do
      assert sidebar |> LazyHTML.query("option[selected]") |> LazyHTML.attribute("value") == [
               "ets"
             ]

      assert sidebar |> LazyHTML.query("option[disabled]") |> LazyHTML.attribute("value") == [
               "os"
             ]
    end
  end

  describe "sort_header" do
    defp sort_header(sort) do
      assigns = %{sort: sort}

      ~H"""
      <table>
        <tr>
          <Components.sort_header by="memory" sort={@sort} myself={nil} class="num">
            Memory
          </Components.sort_header>
        </tr>
      </table>
      """
      |> rendered_to_string()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("th.num")
    end

    test "says which way its column is sorted, and nothing while another is" do
      for {sort, said} <- [
            {{"memory", :asc}, ["ascending"]},
            {{"memory", :desc}, ["descending"]},
            {{"reductions", :desc}, []}
          ] do
        assert sort |> sort_header() |> LazyHTML.attribute("aria-sort") == said
      end
    end

    test "sorts with a button, which Enter presses too" do
      button = {"memory", :asc} |> sort_header() |> LazyHTML.query("button[type=button]")
      assert LazyHTML.text(button) =~ "Memory"
      assert LazyHTML.attribute(button, "phx-click") == ["sort"]
      assert LazyHTML.attribute(button, "phx-value-by") == ["memory"]
    end
  end

  describe "quantity" do
    defp quantity(text) do
      cell = (&Components.quantity/1) |> render_component(text: text) |> LazyHTML.from_fragment()

      {cell |> LazyHTML.text() |> String.trim(),
       cell |> LazyHTML.query(".unit") |> LazyHTML.text()}
    end

    test "has its last unit apart, for the numbers of a column to end at the same place" do
      assert quantity("320 ms") == {"320 ms", " ms"}
      assert quantity("34m 46s") == {"34m 46s", "s"}
      assert quantity("9.2M") == {"9.2M", "M"}
    end

    test "keeps the place of a unit without one" do
      assert quantity("3,000") == {"3,000", ""}
      assert quantity(nil) == {"–", ""}
    end
  end

  describe "sort_rows" do
    defp sorted(values, direction, format) do
      values
      |> Enum.map(&%{value: &1})
      |> Components.sort_rows({"value", direction}, & &1.value)
      |> Enum.map(&(&1.value && format.(&1.value)))
    end

    test "sorts durations, sizes and counts by value, not by their text" do
      assert sorted([10_000, 9_000], :asc, &Components.format_microseconds/1) == ["9 ms", "10 ms"]

      assert sorted([9_000, 10_000], :desc, &Components.format_microseconds/1) == [
               "10 ms",
               "9 ms"
             ]

      sizes = [1_258_291, 921_600]
      assert sorted(sizes, :asc, &Components.format_bytes/1) == ["900.0 KB", "1.2 MB"]
      assert sorted([1_000, 999], :asc, &Components.format_number/1) == ["999", "1,000"]
    end

    test "sorts dates by time" do
      # As terms, the 31st of January is after the 1st of February.
      dates = [~U[2026-02-01 00:00:00Z], ~U[2026-01-31 00:00:00Z]]

      assert sorted(dates, :asc, &DateTime.to_date/1) == [~D[2026-01-31], ~D[2026-02-01]]
      assert dates |> Enum.reverse() |> sorted(:desc, & &1) == dates
    end

    test "keeps rows without a value last, either way" do
      assert sorted([nil, 2, 1], :asc, & &1) == [1, 2, nil]
      assert sorted([nil, 1, 2], :desc, & &1) == [2, 1, nil]
    end
  end
end
