defmodule Phantom.Dashboard.PortReader do
  @moduledoc false
  # Reads one port or socket for the Ports page.

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Tools.Runtime

  @max_bytes 1_000_000

  @doc """
  One port on its own node, or one with a registered name on each node.
  """
  def on_each_node(%{"port" => ref, "nodes" => [picked]}, opts) do
    nodes = nodes_of(ref, picked)
    result = read(ref, nodes, opts)
    answered = Enum.map(result.rows ++ result.errors, & &1.node)

    {:ok,
     Map.merge(result, %{
       rows: ProcessReader.put_owner_names(result.rows, opts),
       asked: length(nodes),
       nodes: nodes,
       absent: nodes -- answered
     })}
  end

  # The runtime's error is that no node that answered has it. The host's caps are
  # for lists: here, a row they drop would look like a closed port.
  defp read(ref, nodes, opts) do
    opts = Keyword.merge(opts, max_rows: length(nodes), max_bytes: @max_bytes)

    case Runtime.port(%{"port" => ref, "nodes" => nodes}, opts) do
      {:ok, result} -> result
      {:error, _not_open} -> %{rows: [], total: 0, notes: [], errors: []}
    end
  end

  defp nodes_of("#" <> _id, "all"), do: [to_string(node())]
  defp nodes_of("#" <> _id, picked), do: [picked]
  defp nodes_of(_name, picked), do: Page.every_node(picked)

  @doc """
  What to open a listed port by: its registered name, or its ID as its own node writes
  it. A node on 0.10.0-rc.1 has none for a socket that isn't a port.

      iex> Phantom.Dashboard.PortReader.ref(%{registered_name: nil, port: "#Port<21234.5>"})
      "#Port<0.5>"

      iex> Phantom.Dashboard.PortReader.ref(%{port: nil})
      nil
  """
  def ref(%{registered_name: "" <> name}), do: name
  def ref(%{port: "" <> port}), do: String.replace(port, ~r/^#Port<\d+\./, "#Port<0.")
  def ref(row), do: row[:socket]
end
