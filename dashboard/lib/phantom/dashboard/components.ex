defmodule Phantom.Dashboard.Components do
  @moduledoc false
  # What the dashboard's pages share.
  use Phoenix.Component

  @doc """
  A page's title and its node picker, which sends the page `select_node` with
  the `node` picked: a node's name, or `all`.
  """
  attr :id, :string, required: true, doc: "the page's own id"
  attr :title, :string, required: true
  attr :nodes, :list, required: true, doc: "the names of the nodes connected, this one first"
  attr :selected, :string, required: true
  attr :target, :any, required: true, doc: "the page's @myself"

  def page_header(assigns) do
    ~H"""
    <header>
      <h1>{@title}</h1>
      <form id={"#{@id}-nodes"} phx-change="select_node" phx-target={@target}>
        <label>
          Node
          <select name="node">
            <option
              :for={name <- node_names(@nodes, @selected)}
              value={name}
              selected={name == @selected}
            >
              {node_label(name)}
            </option>
          </select>
        </label>
      </form>
    </header>
    """
  end

  @doc "The names of the nodes a page can read, this one first."
  def connected_nodes, do: Enum.map([node() | Node.list()], &to_string/1)

  # The node picked stays in the list after it disconnects.
  defp node_names(nodes, selected), do: Enum.uniq((nodes ++ [selected]) -- ["all"]) ++ ["all"]

  defp node_label("all"), do: "All nodes"
  defp node_label(name), do: if(name == to_string(node()), do: "#{name} (this node)", else: name)

  @doc """
  Bytes as people read them.

      iex> Phantom.Dashboard.Components.format_bytes(512)
      "512 B"

      iex> Phantom.Dashboard.Components.format_bytes(1_258_291)
      "1.2 MB"
  """
  def format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  def format_bytes(bytes), do: format_bytes(bytes / 1024, ~w[KB MB GB TB])

  defp format_bytes(size, [unit | larger]) when size < 1024 or larger == [],
    do: "#{:erlang.float_to_binary(size, decimals: 1)} #{unit}"

  defp format_bytes(size, [_unit | larger]), do: format_bytes(size / 1024, larger)
end
