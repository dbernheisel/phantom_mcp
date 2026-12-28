defmodule Phantom.Dashboard.FlowchartTest do
  use ExUnit.Case, async: true

  alias Phantom.Dashboard.Flowchart

  test "draws boxes, in their groups, and what joins them" do
    boxes = [
      %{id: "a", lines: ["OrderLive", "29 processes"], group: "web@10.0.0.5"},
      %{id: "b", lines: ["MyApp.Pricing"], group: "web@10.0.0.5", level: :hot},
      %{id: "c", lines: ["Task"]}
    ]

    edges = [{"a", :monitors, "b"}, {"b", :linked, "c"}, {"c", :supervises, "a"}]

    assert Flowchart.source(boxes, edges) == """
           flowchart LR
           c["Task"]
           subgraph group0["web#64;10.0.0.5"]
           a["OrderLive<br/>29 processes"]
           hot_b["MyApp.Pricing"]
           end
           a -. monitors .-> hot_b
           hot_b --- c
           c --> a
           """
  end

  test "tells the boxes that are linked from those that aren't" do
    boxes = [
      %{id: "a", lines: ["A"]},
      %{id: "b", lines: ["B"], tie: :link},
      %{id: "c", lines: ["C"], tie: :apart, href: "/c"}
    ]

    assert Flowchart.source(boxes, [{"a", :linked, "b"}, {"c", :monitors, "a"}]) == """
           flowchart LR
           a["A"]
           link_b["B"]
           apart_c(["C"])
           a --- link_b
           apart_c -. monitors .-> a
           click apart_c href "/c"
           """
  end

  test "a name can't break out of its box, whatever is in it" do
    name = ~s(x"]; click a "javascript:1" <img> #lt; `b` $$c$$ {:é})
    source = Flowchart.source([%{id: "a", lines: [name]}], [])

    assert ["flowchart LR", "a[\"" <> label, ""] = String.split(source, "\n")
    assert [inside, "]"] = String.split(label, ~s("))
    refute inside =~ ~r/[^A-Za-z0-9 .,_\/;#-]/
    assert inside =~ "#60;img#62;"
  end

  test "a box links to where it leads, and an address can't break out either" do
    href = ~s(/orgs/a"\nclick b/processes?process=%23PID%3C0.5.0%3E)
    source = Flowchart.source([%{id: "a", lines: ["A"], level: :hot, href: href}], [])

    assert source == """
           flowchart LR
           hot_a["A"]
           click hot_a href "/orgs/a%22%0Aclick b/processes?process=%23PID%3C0.5.0%3E"
           """
  end

  test "cuts a long name" do
    source = Flowchart.source([%{id: "a", lines: [String.duplicate("a", 100)]}], [])
    assert source =~ ~s(a["#{String.duplicate("a", 59)}#8230;"])
  end
end
