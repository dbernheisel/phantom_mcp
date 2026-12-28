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

  alias Phantom.Dashboard.Components

  @doc """
  Assigns what the parent passed, and reads when it's new or its node changed.
  A page opens on this node, or the one in `opens_on`.
  """
  def update(assigns, socket, read, opens_on \\ this_node()) do
    socket = assign(socket, Map.merge(defaults(socket, opens_on), assigns))

    if shown(socket.assigns) == socket.assigns[:read],
      do: socket,
      else: read_all(socket, read)
  end

  # What the page is about: the node picked, on Processes the one opened or the LiveView
  # whose processes it lists, on Session trace the ID to find, on Ports and Tables the one
  # opened, and on Tables the kind listed. Processes and Session trace match on it.
  defp shown(assigns) do
    {assigns.selected, assigns[:process], assigns[:find], assigns[:live_view], assigns[:port],
     {assigns[:table_kind], assigns[:table]}}
  end

  defp defaults(%{assigns: %{selected: _node}}, _opens_on), do: %{}

  defp defaults(socket, opens_on),
    do: %{selected: opens_on, picker_target: socket.assigns.myself, runtime_opts: []}

  @doc "The assigns of a page whose parent keeps the node picked, and the process opened."
  def kept_by_parent(node, process, opens_on \\ this_node()),
    do: %{selected: node || opens_on, process: process, picker_target: nil}

  def handle_event("select_node", %{"node" => node}, socket, read),
    do: socket |> assign(selected: node) |> read_all(read)

  def handle_event("refresh", _params, socket, read), do: read_all(socket, read)

  @doc """
  Reads the node picked with one of `Phantom.Tools.Runtime`'s functions, and
  assigns its result to `key` with when it was read and how long that took.
  What was read before stays until then, unless it's another node's. A page that
  still wants that says `keep: true`, and one that doesn't want any of it,
  `keep: false`.
  """
  def read(socket, key, runtime_function, args \\ %{}, opts \\ []) do
    %{selected: node, runtime_opts: runtime_opts, read: read} = socket.assigns
    args = Map.put(args, "nodes", [node])
    keep? = Keyword.get(opts, :keep, shown(socket.assigns) == read)

    assign_async(socket, key, fn -> read_runtime(key, runtime_function, args, runtime_opts) end,
      reset: not keep?
    )
  end

  @doc """
  Reads as `read/5` does, in the order of the page's `sort`, `{column, :asc | :desc}`, which
  the runtime's function sorts by before it cuts. The result has it as `sort`, for the rows
  to keep until they're read in another.
  """
  def read_sorted(socket, key, runtime_function, default) do
    {by, direction} = sort = sort(socket.assigns, default)

    read(
      socket,
      key,
      fn args, opts ->
        with {:ok, result} <- runtime_function.(args, opts),
             do: {:ok, Map.put(result, :sort, sort)}
      end,
      %{"order_by" => by, "direction" => to_string(direction)}
    )
  end

  @doc """
  The page's `sort`, or its `default` while that's by node and only one is shown.

      iex> Phantom.Dashboard.Page.sort(%{selected: "all", sort: {"node", :asc}}, {"memory", :desc})
      {"node", :asc}

      iex> Phantom.Dashboard.Page.sort(%{selected: "a@host", sort: {"node", :asc}}, {"memory", :desc})
      {"memory", :desc}
  """
  def sort(%{selected: "all", sort: sort}, _default), do: sort
  def sort(%{sort: {"node", _direction}}, default), do: default
  def sort(%{sort: sort}, _default), do: sort

  @doc "The page's `sorts`, one for each `table`, after the header of a column of it is picked."
  def toggle_sort(socket, table, by) do
    sorts = socket.assigns.sorts
    assign(socket, sorts: %{sorts | table => Components.toggle_sort(sorts[table], by)})
  end

  @doc """
  The number of the page of rows to read again: the one shown, which after a failed read
  is the one before it, or the first of another node's.
  """
  def number(%{assigns: assigns}, key) do
    case assigns[key] do
      %{ok?: true, result: %{picked: picked, page: page}} when picked == assigns.selected -> page
      _another_node -> 1
    end
  end

  @doc "Reads the page of rows before or after the one shown, with the page's `read`."
  def turn(socket, key, "previous", read), do: read.(socket, max(1, number(socket, key) - 1))
  def turn(socket, key, "next", read), do: read.(socket, number(socket, key) + 1)

  defp read_runtime(key, runtime_function, args, opts) do
    {took, result} = :timer.tc(fn -> runtime_function.(args, opts) end, :millisecond)

    with {:ok, result} <- result do
      {:ok, %{key => Map.merge(result, %{read_at: DateTime.utc_now(), took_ms: took})}}
    end
  end

  defp read_all(socket, read) do
    socket
    |> assign(nodes: connected_nodes(), read: socket.assigns[:read])
    |> read.()
    |> assign(read: shown(socket.assigns))
  end

  @doc "The nodes of a page that reads every one, whichever is picked: that one too, if it's gone."
  def every_node(picked), do: Enum.uniq(connected_nodes() ++ [picked]) -- ["all"]

  @doc """
  Calls one of `Phantom.Tools.Runtime`'s functions for each node apart, since
  its caps are for all the nodes of a call together.
  """
  def read_each(nodes, runtime_function, args, opts) do
    nodes
    |> Task.async_stream(&runtime_function.(Map.put(args, "nodes", [&1]), opts),
      max_concurrency: length(nodes),
      timeout: :infinity
    )
    |> Enum.zip_with(nodes, fn {:ok, {:ok, result}}, node -> {node, result} end)
  end

  @doc "A result without the runtime's note of how many rows it has, for a page whose header says so."
  def without_count_note({:ok, result}) do
    note = "Showing #{length(result.rows)} of #{result.total} rows."
    {:ok, %{result | notes: result.notes -- [note]}}
  end

  # More rows than a page's table has in most applications.
  @whole_rows 5_000
  @whole_bytes 5_000_000

  @doc """
  Calls one of `Phantom.Tools.Runtime`'s functions for every row, for a page that sorts them
  itself before it shows the first `max_rows/1`. The result says so when there are too many.
  """
  def read_whole(runtime_function, args, opts),
    do: args |> runtime_function.(whole_opts(opts)) |> whole()

  @doc "The options to call one of `Phantom.Tools.Runtime`'s functions with for every row."
  def whole_opts(opts) do
    caps = [max_rows: max(@whole_rows, max_rows(opts)), max_bytes: @whole_bytes]
    Keyword.merge(opts, caps)
  end

  @doc "What such a call answered, which says so when there are more."
  def whole({:ok, _result} = answer) do
    {:ok, result} = without_count_note(answer)
    {:ok, %{result | notes: result.notes ++ unread(length(result.rows), result.total)}}
  end

  def whole(error), do: error

  defp unread(read, total) when read < total do
    [
      "Only the first #{Components.format_number(read)} of #{Components.format_number(total)} " <>
        "rows were read. A sort leaves out the rest."
    ]
  end

  defp unread(_read, _total), do: []

  @doc """
  The options to read rows with that have a list each, for a page that sorts the lists: the
  runtime cuts them to fit 50 KB for all nodes together, unless the host set its `:max_bytes`.
  """
  def whole_lists(opts), do: Keyword.put_new(opts, :max_bytes, @whole_bytes)

  @doc "How many of its rows a page shows: the host's `:max_rows`, or 100."
  def max_rows(runtime_opts), do: runtime_opts[:max_rows] || 100

  @doc "How long to measure for: `wanted_ms`, or the host's `:max_window_ms` when that's less."
  def window_ms(runtime_opts, wanted_ms),
    do: min(wanted_ms, runtime_opts[:max_window_ms] || wanted_ms)

  defp this_node, do: to_string(node())

  # This one first.
  defp connected_nodes, do: Enum.map([node() | Node.list()], &to_string/1)
end
