defmodule Phantom.Dashboard.SequenceDiagram do
  @moduledoc false
  # The Mermaid text of a sequence diagram, for `Flowchart.flowchart/1` to draw. The hook
  # in assets/map.js finds the answers that failed by their crosses.

  import Phantom.Dashboard.Flowchart, only: [escape: 1]

  @doc """
  A `caller`'s calls, in order. Each has the `:node` it called, the `:request` and the
  `:answer` in words, whether it `:failed?`, and a `:note`, drawn above the first of the
  calls that share it.
  """
  def source(caller, calls) do
    nodes = calls |> Enum.map(& &1.node) |> Enum.uniq()
    ids = nodes |> Enum.with_index() |> Map.new(fn {node, index} -> {node, "N#{index}"} end)

    [
      "sequenceDiagram",
      " participant C as #{escape(caller)}",
      Enum.map(nodes, &" participant #{ids[&1]} as #{escape(&1)}"),
      calls
      |> Enum.chunk_by(& &1.note)
      |> Enum.map(fn [%{note: note} | _] = calls ->
        [
          if(note, do: " Note over C,N#{length(nodes) - 1}: #{escape(note)}", else: []),
          Enum.map(calls, &messages(&1, ids[&1.node]))
        ]
      end)
    ]
    |> List.flatten()
    |> Enum.map_join(&(&1 <> "\n"))
  end

  defp messages(call, node) do
    arrow = if call.failed?, do: "--x", else: "-->>"

    [
      " C->>#{node}: #{escape(call.request)}",
      " #{node}#{arrow}C: #{escape(call.answer)}"
    ]
  end
end
