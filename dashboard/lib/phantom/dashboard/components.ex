defmodule Phantom.Dashboard.Components do
  @moduledoc false
  # What the dashboard's pages share.
  use Phoenix.Component

  @doc """
  The dashboard's pages, by group. On a narrow screen they're a picker, which
  sends the LiveView `runtime_open_page` with the `page` picked: its path.
  """
  attr :pages, :list,
    required: true,
    doc:
      "maps of `path`, `title` and `group`, and for a page that can't be shown, why: `unavailable`"

  attr :current, :string, required: true, doc: "the path of the page shown"
  attr :base_path, :string, required: true
  attr :node, :string, default: nil, doc: "the node picked, for the pages' links to keep"

  attr :hosted, :boolean, default: false, doc: "whether the page shown is a LiveDashboard page"
  attr :counts, :map, default: %{}, doc: "how many things need someone on a page, by its path"

  def sidebar(assigns) do
    ~H"""
    <nav class="sidebar" aria-label="Runtime pages">
      <b><span aria-hidden="true">👻</span> Runtime Dashboard</b>
      <form id="page-picker" phx-change="runtime_open_page">
        <label>
          Page
          <select name="page">
            <option
              :for={page <- @pages}
              value={page.path}
              selected={page.path == @current}
              disabled={is_map_key(page, :unavailable)}
            >
              {page.title}
            </option>
          </select>
        </label>
      </form>
      <section :for={[%{group: group} | _] = pages <- Enum.chunk_by(@pages, & &1.group)}>
        <h2 :if={group}>{group}</h2>
        <ul>
          <li :for={page <- pages}>
            <.sidebar_page
              page={page}
              current={@current}
              base_path={@base_path}
              node={@node}
              hosted={@hosted}
              count={@counts[page.path]}
            />
          </li>
        </ul>
      </section>
    </nav>
    """
  end

  defp sidebar_page(%{page: %{unavailable: _why}} = assigns) do
    ~H"""
    <button type="button" popovertarget={"unavailable-#{@page.path}"}>{@page.title}</button>
    <div id={"unavailable-#{@page.path}"} popover>
      <b>{@page.title} isn't available</b>
      <p>{@page.unavailable}</p>
      <p :if={@page[:more_info_url]}><a href={@page.more_info_url}>More about it</a></p>
    </div>
    """
  end

  defp sidebar_page(assigns) do
    ~H"""
    <.link {opening(assigns)} aria-current={@page.path == @current && "page"}>
      {@page.title} <span :if={@count} class="count">{@count}</span>
    </.link>
    """
  end

  # The dashboard's pages and LiveDashboard's have a script each, so going from
  # one to the other loads the page anew.
  defp opening(%{page: page, hosted: hosted?} = assigns) do
    to = page_path(assigns.base_path, page, assigns.node)

    case {hosted?, is_map_key(page, :hosted)} do
      {false, false} -> [patch: to]
      {true, true} -> [navigate: to]
      _another_kind -> [href: to]
    end
  end

  @doc """
  Where a page is, for the node picked. Without one, for the node that serves
  it. On Processes, it can have the process opened too.
  """
  def page_path(base_path, page, node, process \\ nil)

  # Where PageBuilder's own links lead. Only one node can be picked there.
  def page_path(base_path, %{hosted: path}, node, _process) do
    if node in [nil, "all", to_string(node())],
      do: "#{base_path}/pages/#{path}",
      else: "#{base_path}/pages/#{URI.encode_www_form(node)}/#{path}"
  end

  def page_path(base_path, page, node, process) do
    query = for {_key, "" <> _} = kept <- [node: node, process: process], do: kept
    path = "#{base_path}/#{page.path}"
    if query == [], do: path, else: "#{path}?#{URI.encode_query(query)}"
  end

  @doc """
  A page: its header and, once read, what's in it, which gets the result.

  The header has the title, what was read and when, the page's own controls, a
  node picker, which sends `select_node` with the `node` picked (a node's name,
  or `all`), and Refresh, which sends `refresh`.
  """
  attr :id, :string, required: true, doc: "the page's own id"
  attr :title, :string, required: true
  attr :nodes, :list, required: true, doc: "the names of the nodes connected, this one first"
  attr :selected, :string, required: true
  attr :picker_target, :any, required: true, doc: "who gets `select_node`; nil is the LiveView"
  attr :myself, :any, required: true
  attr :result, Phoenix.LiveView.AsyncResult, required: true, doc: "as `Page.read/5` assigns it"
  attr :picker, :boolean, default: true, doc: "whether it has a node picker"
  attr :verb, :string, default: "read", doc: "what Refresh did, with when"

  slot :meta, doc: "what was read, in a few words"
  slot :controls
  slot :inner_block, required: true

  def page(assigns) do
    ~H"""
    <div id={@id} class="page">
      <header>
        <h1>{@title}</h1>
        <p class="meta">
          <%= if @result.ok? do %>
            {render_slot(@meta, @result.result)}
            <span>{@verb} at {Calendar.strftime(@result.result.read_at, "%H:%M:%S")} UTC</span>
          <% end %>
        </p>
        {render_slot(@controls)}
        <.node_picker
          :if={@picker}
          id={"#{@id}-nodes"}
          nodes={node_names(@nodes, @selected) ++ ["all"]}
          selected={@selected}
          event="select_node"
          target={@picker_target}
        />
        <button type="button" phx-click={!@result.loading && "refresh"} phx-target={@myself}>
          {if @result.ok? && @result.loading, do: "Refreshing…", else: "Refresh"}
        </button>
      </header>
      <p :if={@result.failed} role="alert">
        Couldn't read the runtime. {if @result.ok?, do: "This is what was read before."}
      </p>
      <div :if={!@result.ok? && @result.loading} role="status" class="loading">
        <span>Loading…</span>
      </div>
      <%= if @result.ok? do %>
        <.missing_nodes result={@result.result} asked={asked(@result.result, @nodes, @selected)} />
        <ul :if={@result.result.notes != []} class="notes">
          <li :for={note <- @result.result.notes}>{note}</li>
        </ul>
        {render_slot(@inner_block, @result.result)}
      <% end %>
    </div>
    """
  end

  @doc "The picker in a page's header, which sends `event` with the `node` picked."
  attr :id, :string, required: true
  attr :nodes, :list, required: true
  attr :selected, :string, required: true
  attr :event, :string, required: true
  attr :target, :any, default: nil

  def node_picker(assigns) do
    ~H"""
    <form id={@id} phx-change={@event} phx-target={@target}>
      <label>
        Node
        <select name="node">
          <option :for={name <- @nodes} value={name} selected={name == @selected}>
            {node_label(name)}
          </option>
        </select>
      </label>
    </form>
    """
  end

  defp missing_nodes(assigns) do
    ~H"""
    <p :for={error <- @result.errors} role="alert">
      {if length(@result.errors) < @asked, do: "Partial: "}{missing_node(error, @result.took_ms)}
    </p>
    """
  end

  defp missing_node(%{node: node, error: "timeout"}, took_ms),
    do: "#{node} timed out after #{format_duration(took_ms)}."

  defp missing_node(%{node: node, error: error}, _took_ms), do: "#{node}: #{error}"

  # How many nodes the page asked, which can be more than the one picked.
  defp asked(%{asked: asked}, _nodes, _selected), do: asked
  defp asked(_result, nodes, "all"), do: length(nodes)
  defp asked(_result, _nodes, _name), do: 1

  # The node picked stays in the list after it disconnects.
  defp node_names(nodes, selected), do: Enum.uniq(nodes ++ [selected]) -- ["all"]

  defp node_label("all"), do: "All nodes"
  defp node_label(name), do: if(name == to_string(node()), do: "#{name} (this node)", else: name)

  @doc "Picks between a page's table and its map, with `show` and the `view` picked."
  attr :view, :string, required: true
  attr :myself, :any, required: true

  def view_picker(assigns) do
    ~H"""
    <span class="seg" role="group" aria-label="Show as">
      <button
        :for={{view, title} <- [{"table", "Table"}, {"map", "Map"}]}
        type="button"
        aria-pressed={to_string(view == @view)}
        phx-click="show"
        phx-value-view={view}
        phx-target={@myself}
      >
        {title}
      </button>
    </span>
    """
  end

  @doc """
  How urgent a number of messages waiting is, which is also its class.

      iex> Enum.map([99, 100, 999, 1_000], &Phantom.Dashboard.Components.queue_level/1)
      [nil, :warn, :warn, :hot]
  """
  def queue_level(waiting) when waiting >= 1_000, do: :hot
  def queue_level(waiting) when waiting >= 100, do: :warn
  def queue_level(_waiting), do: nil

  @doc """
  How many rows are shown, of how many.

      iex> Phantom.Dashboard.Components.top(%{rows: [1, 2], total: 14_210}, "process", "processes")
      "Top 2 of 14,210"

      iex> Phantom.Dashboard.Components.top(%{rows: [1, 2], total: 2}, "process", "processes")
      "2 processes"
  """
  def top(%{rows: rows, total: total}, _one, _many) when length(rows) < total,
    do: "Top #{length(rows)} of #{format_number(total)}"

  def top(%{total: total}, one, many), do: count(total, one, many)

  @doc """
  A whole number, with its thousands apart.

      iex> Enum.map([0, 999, 1_000, 1_234_567], &Phantom.Dashboard.Components.format_number/1)
      ["0", "999", "1,000", "1,234,567"]
  """
  def format_number(number),
    do: number |> to_string() |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")

  @doc """
  A large number, rounded.

      iex> Enum.map([999, 410_300, 9_200_000, 12_340_000_000], &Phantom.Dashboard.Components.format_rounded/1)
      ["999", "410k", "9.2M", "12.3B"]
  """
  def format_rounded(number) when number < 1_000, do: to_string(number)
  def format_rounded(number) when number < 1_000_000, do: "#{div(number, 1_000)}k"

  def format_rounded(number) when number < 1_000_000_000,
    do: "#{one_decimal(number / 1_000_000)}M"

  def format_rounded(number), do: "#{one_decimal(number / 1_000_000_000)}B"

  defp one_decimal(number), do: :erlang.float_to_binary(number, decimals: 1)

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
    do: "#{one_decimal(size)} #{unit}"

  defp format_bytes(size, [_unit | larger]), do: format_bytes(size / 1024, larger)

  @doc """
  A change in bytes, with its sign.

      iex> Phantom.Dashboard.Components.format_bytes_change(-2048)
      "-2.0 KB"

      iex> Phantom.Dashboard.Components.format_bytes_change(0)
      "0 B"
  """
  def format_bytes_change(bytes) when bytes > 0, do: "+#{format_bytes(bytes)}"
  def format_bytes_change(bytes) when bytes < 0, do: "-#{format_bytes(-bytes)}"
  def format_bytes_change(0), do: format_bytes(0)

  @doc """
  Milliseconds as people read them.

      iex> Phantom.Dashboard.Components.format_duration(200)
      "200 ms"

      iex> Phantom.Dashboard.Components.format_duration(5_003)
      "5 s"
  """
  def format_duration(ms) when ms < 1_000, do: "#{ms} ms"
  def format_duration(ms), do: "#{round(ms / 1_000)} s"

  @doc """
  Microseconds as people read them.

      iex> Enum.map([340, 1_000, 319_600, 999_600, 1_940_000], &Phantom.Dashboard.Components.format_microseconds/1)
      ["340 µs", "1 ms", "320 ms", "1.0 s", "1.9 s"]

      iex> Enum.map([7.4, 4_541], &Phantom.Dashboard.Components.format_microseconds/1)
      ["7 µs", "4.5 ms"]
  """
  def format_microseconds(us) when us < 1_000, do: "#{round(us)} µs"

  def format_microseconds(us) when us < 9_950,
    do: "#{String.trim_trailing(one_decimal(us / 1_000), ".0")} ms"

  def format_microseconds(us) when us < 999_500, do: "#{round(us / 1_000)} ms"
  def format_microseconds(us), do: "#{one_decimal(us / 1_000_000)} s"

  @doc """
  A time, with its date when that isn't the day the page was read.

      iex> Phantom.Dashboard.Components.format_time(~U[2026-12-23 14:01:37Z], ~U[2026-12-23 15:00:00Z])
      "14:01:37"

      iex> Phantom.Dashboard.Components.format_time(~U[2026-12-22 14:01:37Z], ~U[2026-12-23 15:00:00Z])
      "2026-12-22 14:01:37"
  """
  def format_time(at, read_at) do
    if DateTime.to_date(at) == DateTime.to_date(read_at),
      do: Calendar.strftime(at, "%H:%M:%S"),
      else: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
  end

  @doc """
  A number with its noun.

      iex> Phantom.Dashboard.Components.count(1, "node", "nodes")
      "1 node"

      iex> Phantom.Dashboard.Components.count(3, "node", "nodes")
      "3 nodes"
  """
  def count(1, one, _many), do: "1 #{one}"
  def count(number, _one, many), do: "#{format_number(number)} #{many}"
end
