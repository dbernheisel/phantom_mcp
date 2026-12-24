defmodule Phantom.Dashboard.SupervisorTree do
  @moduledoc false
  # An application's supervision tree on one node, from the rows of
  # Phantom.Tools.Runtime.supervisors/2: each child after its supervisor, with
  # its depth.

  alias Phantom.Dashboard.ProcessReader

  # A supervisor with more children than this has their number on the map.
  @most_children 10
  @most_boxes 60

  @doc "The tree of `rows`, the first of `total`, or nil without any."
  def build([], _total), do: nil

  def build([first | _] = rows, total) do
    cut? = total > length(rows)

    %{
      name: first.supervisor,
      module: nil,
      kind: "supervisor",
      status: "running",
      error: nil,
      cut?: cut?,
      below: nest(rows, cut?)
    }
  end

  # The rows end below the last child, so any count there is of at least that many.
  defp nest([], _cut?), do: []

  defp nest([row | rows], cut?) do
    {below, rest} = Enum.split_while(rows, &(&1.depth > row.depth))
    cut_here? = cut? and rest == []

    child = %{
      name: name(row),
      module: row.module,
      kind: row.type,
      status: row.status,
      error: row.error,
      cut?: cut_here?,
      below: nest(below, cut_here?)
    }

    [child | nest(rest, cut?)]
  end

  @doc "What to call a child: its ID, or what it runs when its supervisor gives it none."
  def name(%{id: id}) when id not in [nil, ":undefined"], do: id
  def name(%{pid: nil, module: module}), do: module
  def name(%{pid: pid}), do: ProcessReader.local_pid(pid)

  @doc "Every process of the tree in order, with its `level` in it and how many `children` it has."
  def rows(tree), do: rows(tree, 0)

  defp rows(child, level) do
    row =
      child
      |> Map.take([:name, :module, :kind, :status, :error])
      |> Map.merge(%{level: level, children: children(child)})

    [row | Enum.flat_map(child.below, &rows(&1, level + 1))]
  end

  defp children(%{kind: "supervisor"} = child),
    do: "#{length(supervised(child))}#{if child.cut?, do: "+"}"

  defp children(_child), do: nil

  defp supervised(child), do: Enum.filter(child.below, &(&1.kind in ["supervisor", "worker"]))
  defp linked(child), do: Enum.filter(child.below, &(&1.kind == "linked"))

  @doc "How many of the children read run, and how many are restarting."
  def health(tree) do
    children =
      for %{level: level, kind: kind} = row <- rows(tree), level > 0, kind != "linked", do: row

    %{
      running: Enum.count(children, &(&1.status == "running")),
      restarting: Enum.count(children, &restarting?/1)
    }
  end

  def restarting?(row), do: row.status == "restarting"

  @doc """
  The boxes and edges of the tree's map, those nearest the top, and how many
  boxes there would be without a limit.
  """
  def map(tree) do
    all = tree |> boxes("0", nil) |> Enum.sort_by(& &1.level_down)
    boxes = Enum.take(all, @most_boxes)
    edges = for %{edge: edge} when edge != nil <- boxes, do: edge
    {boxes, edges, length(all)}
  end

  # The top's children are always drawn.
  defp boxes(child, id, edge) do
    supervised = supervised(child)
    counted? = edge != nil and length(supervised) > @most_children
    restarting = if counted?, do: Enum.count(supervised, &restarting?/1), else: 0

    lines =
      [title(child)] ++
        if(restarting?(child), do: ["restarting"], else: []) ++
        if(counted?, do: ["#{children(child)} children"], else: []) ++
        if(restarting > 0, do: ["#{restarting} restarting"], else: [])

    box = %{
      id: "n" <> id,
      lines: lines,
      level: if(restarting?(child) or restarting > 0, do: :warn),
      level_down: id |> String.split("_") |> length(),
      edge: edge
    }

    below = if counted?, do: [], else: supervised

    [box | linked_box(child, id)] ++
      (below
       |> Enum.with_index()
       |> Enum.flat_map(fn {child, index} ->
         boxes(child, "#{id}_#{index}", {"n#{id}", :supervises, "n#{id}_#{index}"})
       end))
  end

  # An unnamed child is known by what it runs, not by its pid.
  defp title(%{name: "#PID<" <> _, module: "" <> module}), do: module
  defp title(child), do: child.name || child.error

  defp linked_box(child, id) do
    case child |> linked() |> Enum.flat_map(&rows/1) |> length() do
      0 ->
        []

      count ->
        [
          %{
            id: "n#{id}_linked",
            lines: [
              "Linked, not supervised",
              if(count == 1, do: "1 process", else: "#{count} processes")
            ],
            level: nil,
            level_down: length(String.split(id, "_")) + 1,
            edge: {"n#{id}", :linked_only, "n#{id}_linked"}
          }
        ]
    end
  end
end
