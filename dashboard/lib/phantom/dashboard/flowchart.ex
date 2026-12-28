defmodule Phantom.Dashboard.Flowchart do
  @moduledoc false
  # Draws boxes and arrows as a map, which the hook in assets/map.js gives to
  # Pele as Mermaid text.
  use Phoenix.Component

  @arrows %{
    supervises: "-->",
    linked: "---",
    linked_only: "-.-",
    monitors: "-. monitors .->",
    sends: "-->"
  }

  @longest_line 60

  @doc "A map, with its buttons to zoom. `label` says in words what it shows."
  attr :id, :string, required: true
  attr :source, :string, required: true, doc: "as `source/2` returns it"
  attr :label, :string, required: true
  attr :script, :string, required: true, doc: "where Pele is"
  attr :links, :boolean, default: false, doc: "whether its boxes can have an `:href`"

  def flowchart(assigns) do
    ~H"""
    <div
      id={@id}
      class="map"
      phx-hook="RuntimeMap"
      phx-update="ignore"
      data-source={@source}
      data-label={@label}
      data-script={@script}
    >
      <div role={if @links, do: "group", else: "img"}>Drawing…</div>
      <button type="button" data-zoom="1.4" aria-label="Zoom in">+</button>
      <button type="button" data-zoom="0.7" aria-label="Zoom out">−</button>
      <button type="button" data-zoom="reset" aria-label="Reset the zoom">⟲</button>
    </div>
    """
  end

  @doc """
  The Mermaid text of a flowchart.

  A box has an `:id`, its `:lines` of text, and optionally the `:group` it's
  drawn in, the `:href` it links to, and a `:level` of `:hot` or `:warn`, or a `:tie` to the
  box it's around: `:link`, or `:apart`, which is drawn as a pill. The stylesheet finds
  either at the start of its ID. An edge is `{from, kind, to}`.
  """
  def source(boxes, edges) do
    ids = Map.new(boxes, &{&1.id, drawn_id(&1)})
    {alone, grouped} = Enum.split_with(boxes, &(&1[:group] == nil))

    groups =
      grouped
      |> Enum.group_by(& &1.group)
      |> Enum.with_index(fn {name, boxes}, index ->
        [~s(subgraph group#{index}["#{escape(name)}"]), Enum.map(boxes, &box/1), "end"]
      end)

    arrows = for {from, kind, to} <- edges, do: "#{ids[from]} #{@arrows[kind]} #{ids[to]}"

    links = for %{href: "" <> href} = box <- boxes, do: link(drawn_id(box), href)

    ["flowchart LR", Enum.map(alone, &box/1), groups, arrows, links]
    |> List.flatten()
    |> Enum.map_join(&(&1 <> "\n"))
  end

  defp box(%{tie: :apart} = box), do: ~s{#{drawn_id(box)}(["#{text(box)}"])}
  defp box(box), do: ~s(#{drawn_id(box)}["#{text(box)}"])

  defp text(box), do: Enum.map_join(box.lines, "<br/>", &escape/1)

  # An address is already encoded, but for what the host's path has in it.
  defp link(id, href), do: ~s(click #{id} href "#{URI.encode(href, &(&1 not in ~c("\n\r)))}")

  defp drawn_id(%{level: level, id: id}) when level != nil, do: "#{level}_#{id}"
  defp drawn_id(%{tie: tie, id: id}), do: "#{tie}_#{id}"
  defp drawn_id(%{id: id}), do: id

  @doc "A text for a diagram. It can hold anything, so all but the plainest characters are entities."
  def escape(text) do
    for <<char::utf8 <- shorten(text)>>, into: "" do
      if char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in ~c" ._,/-",
        do: <<char>>,
        else: "##{char};"
    end
  end

  defp shorten(text) do
    if String.length(text) > @longest_line,
      do: String.slice(text, 0, @longest_line - 1) <> "…",
      else: text
  end
end
