defmodule Phantom.Dashboard.ETSReader do
  @moduledoc false
  # Reads one ETS table for the Tables page, with the processes around it.

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Tools.Runtime

  @max_bytes 1_000_000

  @doc "One table on its own node, or a named one on each node."
  def on_each_node(%{"table" => ref, "nodes" => [picked]}, opts) do
    nodes = nodes_of(ref, picked)
    result = read(ref, nodes, opts)
    answered = Enum.map(result.rows ++ result.errors, & &1.node)

    {:ok,
     Map.merge(result, %{
       rows: ProcessReader.put_around_tables(result.rows, opts),
       asked: length(nodes),
       nodes: nodes,
       absent: nodes -- answered
     })}
  end

  # The runtime's error is that no node that answered has it. The host's caps are
  # for lists: here, a row they drop would look like a table that's gone.
  defp read(ref, nodes, opts) do
    opts = Keyword.merge(opts, max_rows: length(nodes), max_bytes: @max_bytes)

    case Runtime.ets_table(%{"table" => ref, "nodes" => nodes}, opts) do
      {:ok, result} -> result
      {:error, _gone} -> %{rows: [], total: 0, notes: [], errors: []}
    end
  end

  defp nodes_of("#" <> _id, "all"), do: [to_string(node())]
  defp nodes_of("#" <> _id, picked), do: [picked]
  defp nodes_of(_name, picked), do: Page.every_node(picked)

  @doc """
  What to open a listed table by: its name, or its ID when others can have the name too.

      iex> Phantom.Dashboard.ETSReader.ref(%{named_table: true, name: "MyApp.Cache", id: "#Reference<0.1.2.3>"})
      "MyApp.Cache"

      iex> Phantom.Dashboard.ETSReader.ref(%{named_table: false, name: "MyApp.Cache", id: "#Reference<0.1.2.3>"})
      "#Reference<0.1.2.3>"
  """
  def ref(%{named_table: true, name: name}), do: name
  def ref(%{id: id}), do: id

  @doc """
  Where Mnesia keeps a table, in words.

      iex> Phantom.Dashboard.ETSReader.storage("disc_copies")
      "memory and disk"
  """
  def storage("ram_copies"), do: "memory"
  def storage("disc_copies"), do: "memory and disk"
  def storage("disc_only_copies"), do: "disk only"
  def storage(another_backend), do: another_backend
end
