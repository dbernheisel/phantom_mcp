defmodule Phantom.Dashboard.Page do
  @moduledoc false
  # What every page does the same: it reads when it opens, when a node is
  # picked and on Refresh, and never on its own.
  #
  # A page gives `update/3` and `handle_event/4` its own `read` function, which
  # calls `read/4` for each thing it shows.
  #
  # Alone in a host's LiveView, a page keeps the node picked itself. The
  # dashboard passes it a `node`, or nil for the one that serves it, and gets
  # the picker's `select_node` instead, to keep the node from page to page.

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [assign_async: 4]

  @doc "Assigns what the parent passed, and reads when it's new or its node changed."
  def update(assigns, socket, read) do
    socket = assign(socket, Map.merge(defaults(socket), assigns))

    if socket.assigns.selected == socket.assigns[:read_node],
      do: socket,
      else: read_all(socket, read)
  end

  defp defaults(%{assigns: %{selected: _node}}), do: %{}

  defp defaults(socket),
    do: %{selected: this_node(), picker_target: socket.assigns.myself, runtime_opts: []}

  @doc "The assigns of a page whose parent keeps the node picked."
  def kept_by_parent(node), do: %{selected: node || this_node(), picker_target: nil}

  def handle_event("select_node", %{"node" => node}, socket, read),
    do: socket |> assign(selected: node) |> read_all(read)

  def handle_event("refresh", _params, socket, read), do: read_all(socket, read)

  @doc """
  Reads the node picked with one of `Phantom.Tools.Runtime`'s functions, and
  assigns its result to `key` with when it was read and how long that took.
  What was read before stays until then, unless it's another node's.
  """
  def read(socket, key, runtime_function, args \\ %{}) do
    %{selected: node, runtime_opts: opts, read_node: read_node} = socket.assigns
    args = Map.put(args, "nodes", [node])

    assign_async(socket, key, fn -> read_runtime(key, runtime_function, args, opts) end,
      reset: node != read_node
    )
  end

  defp read_runtime(key, runtime_function, args, opts) do
    {took, result} = :timer.tc(fn -> runtime_function.(args, opts) end, :millisecond)

    with {:ok, result} <- result do
      {:ok, %{key => Map.merge(result, %{read_at: DateTime.utc_now(), took_ms: took})}}
    end
  end

  defp read_all(socket, read) do
    socket
    |> assign(nodes: connected_nodes(), read_node: socket.assigns[:read_node])
    |> read.()
    |> assign(read_node: socket.assigns.selected)
  end

  @doc "How long to measure for: `wanted_ms`, or the host's `:max_window_ms` when that's less."
  def window_ms(runtime_opts, wanted_ms),
    do: min(wanted_ms, runtime_opts[:max_window_ms] || wanted_ms)

  defp this_node, do: to_string(node())

  # This one first.
  defp connected_nodes, do: Enum.map([node() | Node.list()], &to_string/1)
end
