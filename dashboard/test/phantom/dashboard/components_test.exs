defmodule Phantom.Dashboard.ComponentsTest do
  use ExUnit.Case, async: true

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
end
