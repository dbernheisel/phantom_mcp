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
      "maps of `path`, `title` and `group`, and for a page that can't be shown, why: " <>
        "`unavailable`, under its `unavailable_title`, if it has one"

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
      <b>{@page[:unavailable_title] || "#{@page.title} isn't available"}</b>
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
  it. On Processes, it can have the process opened too, or as `linked` the LiveView
  whose processes to list, `{:live_view, name}`, the part of a name to find, `{:name, name}`,
  or a list of both. On Ports, `linked` is the port opened,
  `{:port, ref}`. On Session trace, `linked` is the
  session or trace to show, as `SessionTrace.linked/1` has it.
  """
  def page_path(base_path, page, node, process \\ nil, linked \\ nil)

  # Where PageBuilder's own links lead. Only one node can be picked there.
  def page_path(base_path, %{hosted: path}, node, _process, _linked) do
    if node in [nil, "all", to_string(node())],
      do: "#{base_path}/pages/#{path}",
      else: "#{base_path}/pages/#{URI.encode_www_form(node)}/#{path}"
  end

  def page_path(base_path, page, node, process, linked) do
    query =
      for {_key, "" <> _} = kept <- [{:node, node}, {:process, process} | List.wrap(linked)],
          do: kept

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
  attr :notes_below, :boolean, default: false, doc: "whether the notes are after what's in it"

  slot :meta, doc: "what was read, in a few words"
  slot :controls
  slot :filter, doc: "what narrows the rows, which stays while they're read"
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
      {render_slot(@filter)}
      <p :if={@result.failed} role="alert">
        Couldn't read the runtime. {if @result.ok?, do: "This is what was read before."}
      </p>
      <div :if={!@result.ok? && @result.loading} role="status" class="loading">
        <span>Loading…</span>
      </div>
      <%= if @result.ok? do %>
        <.missing_nodes result={@result.result} asked={asked(@result.result, @nodes, @selected)} />
        <.notes :if={!@notes_below} notes={@result.result.notes} />
        {render_slot(@inner_block, @result.result)}
        <.notes :if={@notes_below} notes={@result.result.notes} />
      <% end %>
    </div>
    """
  end

  defp notes(assigns) do
    ~H"""
    <ul :if={@notes != []} class="notes">
      <li :for={note <- @notes}>{note}</li>
    </ul>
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

  @doc """
  Why a node isn't in a result, one of whose `errors` it is.

      iex> Phantom.Dashboard.Components.missing_node(%{node: "a@host", error: "timeout"}, 5_003)
      "a@host timed out after 5 s."
  """
  # A page that reads more than once says how long it waited for the node.
  def missing_node(%{error: "timeout", took_ms: waited_ms} = error, _took_ms),
    do: missing_node(Map.delete(error, :took_ms), waited_ms)

  def missing_node(%{node: node, error: "timeout"}, took_ms),
    do: "#{node} timed out after #{format_duration(took_ms)}."

  def missing_node(%{node: node, error: error}, _took_ms), do: "#{node}: #{error}"

  # How many nodes the page asked, which can be more than the one picked.
  defp asked(%{asked: asked}, _nodes, _selected), do: asked
  defp asked(_result, nodes, "all"), do: length(nodes)
  defp asked(_result, _nodes, _name), do: 1

  # The node picked stays in the list after it disconnects.
  defp node_names(nodes, selected), do: Enum.uniq(nodes ++ [selected]) -- ["all"]

  defp node_label("all"), do: "All nodes"
  defp node_label(name), do: if(name == to_string(node()), do: "#{name} (this node)", else: name)

  @doc "Picks one of a page's `views`, by default its table or its map, with `show` and the `view` picked."
  attr :view, :string, required: true

  attr :views, :list,
    default: [{"table", "Table"}, {"map", "Map"}],
    doc: "`{view, title}` of each"

  attr :myself, :any, required: true

  def view_picker(assigns) do
    ~H"""
    <span class="seg" role="group" aria-label="Show as">
      <button
        :for={{view, title} <- @views}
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
  What a node's column says when one process or port couldn't be read there.

      iex> Enum.map(["timeout", "** (UndefinedFunctionError)"], &Phantom.Dashboard.Components.unread/1)
      ["Didn't answer", "Couldn't be read"]
  """
  def unread(error) when error in ["timeout", "noconnection", "not connected"],
    do: "Didn't answer"

  def unread(_error), do: "Couldn't be read"

  @doc "A process, which links to its page when the dashboard is around it, at `base_path`."
  attr :pid, :string, required: true, doc: "as its own node writes it"
  attr :name, :string, required: true
  attr :node, :string, required: true
  attr :base_path, :string, required: true

  def process_link(%{base_path: nil} = assigns), do: ~H"<code>{@name}</code>"

  # A port or a process on another node isn't one that this node's page can open.
  def process_link(%{pid: "#PID<0." <> _} = assigns) do
    ~H"""
    <.link patch={page_path(@base_path, %{path: "processes"}, @node, @pid)}><code>{@name}</code></.link>
    """
  end

  def process_link(assigns), do: ~H"<code>{@name}</code>"

  @doc """
  A process or a port, as `ProcessReader` has it: its `label`, what opens it as `open` and its
  `node`. It links to its page when the dashboard is around it.
  """
  attr :member, :map, required: true
  attr :base_path, :string, required: true

  def member_link(assigns) do
    assigns = assign(assigns, :path, member_path(assigns.member, assigns.base_path))

    if assigns.path,
      do: ~H"<.link patch={@path}><code>{@member.label}</code></.link>",
      else: ~H"<code>{@member.label}</code>"
  end

  @doc "Where `member_link/1` leads, or nil."
  def member_path(_member, nil), do: nil
  def member_path(%{open: nil}, _base_path), do: nil

  def member_path(%{open: {:process, ref}, node: node}, base_path),
    do: page_path(base_path, %{path: "processes"}, node, ref)

  def member_path(%{open: {:port, _ref} = port, node: node}, base_path),
    do: page_path(base_path, %{path: "ports"}, node, nil, port)

  @doc """
  What a port is, from its runtime type.

      iex> Phantom.Dashboard.Components.port_type(%{type: "stream", local_address: "127.0.0.1:80"})
      "tcp"
  """
  # A Unix domain socket has a path for an address.
  def port_type(%{local_address: "/" <> _}), do: "unix"
  def port_type(%{type: "stream"}), do: "tcp"
  def port_type(%{type: "dgram"}), do: "udp"
  def port_type(%{type: type}), do: type

  @doc """
  A port's state in a word. The runtime's drivers name the same states differently, several
  at a time.

      iex> Enum.map([nil, ["listen", "open"], ["bound", "listening"]], &Phantom.Dashboard.Components.port_state/1)
      [nil, "listening", "listening"]
  """
  def port_state(nil), do: nil

  def port_state(states) do
    cond do
      "connected" in states -> "connected"
      "listen" in states or "listening" in states -> "listening"
      "bound" in states -> "bound"
      true -> Enum.join(states, ", ")
    end
  end

  @doc """
  The header of a column that sorts its table. A click, or Enter, sends `event` with the
  column as `by`, for `toggle_sort/2`.
  """
  attr :by, :string, required: true, doc: "the column's name"

  attr :sort, :any,
    required: true,
    doc: "how the rows shown are sorted, `{by, :asc | :desc}`: at first, the page's own order"

  attr :myself, :any, required: true
  attr :event, :string, default: "sort", doc: "another one for a page's second table"
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def sort_header(assigns) do
    ~H"""
    <th class={@class} aria-sort={aria_sort(@sort, @by)}>
      <button type="button" phx-click={@event} phx-value-by={@by} phx-target={@myself}>
        {render_slot(@inner_block)}
      </button>
    </th>
    """
  end

  defp aria_sort({by, :asc}, by), do: "ascending"
  defp aria_sort({by, :desc}, by), do: "descending"
  defp aria_sort(_another_column, _by), do: nil

  @doc "A `sort_header/1` for each of a table's columns."
  attr :columns, :list, required: true, doc: "`{by, title, class}` of each"
  attr :sort, :any, required: true
  attr :myself, :any, required: true
  attr :event, :string, default: "sort"
  attr :rows, :list, default: nil, doc: "the table's, as one row has nothing to sort"

  def sort_headers(%{rows: [_only]} = assigns),
    do: ~H"<th :for={{_by, title, class} <- @columns} class={class}>{title}</th>"

  def sort_headers(assigns) do
    ~H"""
    <.sort_header
      :for={{by, title, class} <- @columns}
      by={by}
      sort={@sort}
      event={@event}
      myself={@myself}
      class={class}
    >
      {title}
    </.sort_header>
    """
  end

  @doc """
  The sort after a column's header is picked: ascending, or descending when it was ascending.

      iex> Phantom.Dashboard.Components.toggle_sort({"size", :desc}, "memory")
      {"memory", :asc}

      iex> Phantom.Dashboard.Components.toggle_sort({"memory", :asc}, "memory")
      {"memory", :desc}

      iex> Phantom.Dashboard.Components.toggle_sort({"memory", :desc}, "memory")
      {"memory", :asc}
  """
  def toggle_sort({by, :asc}, by), do: {by, :desc}
  def toggle_sort(_sort, by), do: {by, :asc}

  @doc """
  The `sort` picked, or the table's `default` when none is, or when the column picked isn't
  one of the table's now, such as **Node** with one node.

      iex> columns = [{"queue", "Queue", nil}, {"available", "Available", "num"}]
      iex> for sort <- [{"queue", :asc}, {"node", :asc}, nil],
      ...>     do: Phantom.Dashboard.Components.shown_sort(sort, columns, {"available", :desc})
      [{"queue", :asc}, {"available", :desc}, {"available", :desc}]
  """
  def shown_sort({by, _direction} = sort, columns, default),
    do: if(List.keymember?(columns, by, 0), do: sort, else: default)

  def shown_sort(nil, _columns, default), do: default

  @doc """
  Sorts rows by what `value` has of each, such as its bytes and not their text. Rows
  without a value, or with an empty one, are last either way, and without a sort they stay
  as they are. It's for a page that has every row: one that cuts them has its reader sort
  first.

      iex> rows = [%{bytes: 1_258_291}, %{bytes: nil}, %{bytes: 921_600}]
      iex> Phantom.Dashboard.Components.sort_rows(rows, {"size", :asc}, & &1.bytes)
      [%{bytes: 921_600}, %{bytes: 1_258_291}, %{bytes: nil}]
  """
  def sort_rows(rows, nil, _value), do: rows

  def sort_rows(rows, {_by, direction}, value) do
    {without, with_value} = Enum.split_with(rows, &(value.(&1) in [nil, "", []]))
    Enum.sort_by(with_value, &comparable(value.(&1)), direction) ++ without
  end

  # As terms, DateTimes compare by their fields and not by time.
  defp comparable(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp comparable(value), do: value

  @doc "How many of a table's rows are shown, when that's not all of them."
  attr :shown, :integer, required: true, doc: "the most there can be"
  attr :rows, :list, required: true, doc: "all of them"

  def cut_rows(assigns) do
    ~H"""
    <p :if={length(@rows) > @shown} class="mute">
      Showing {format_number(@shown)} of {format_number(length(@rows))}.
    </p>
    """
  end

  @doc """
  A version to sort by, with its numbers as numbers.

      iex> Enum.sort_by(["1.10.0", "1.9.0"], &Phantom.Dashboard.Components.numbers_apart/1)
      ["1.9.0", "1.10.0"]
  """
  # It can be any text, such as one that a client gives.
  def numbers_apart(version) do
    for [part] <- Regex.scan(~r/\d+|\D+/, version) do
      case Integer.parse(part) do
        {number, ""} -> number
        _text -> part
      end
    end
  end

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

      iex> Enum.map([59_499, 59_500, 3_660_000], &Phantom.Dashboard.Components.format_duration/1)
      ["59 s", "1m", "1h 1m"]
  """
  def format_duration(ms) when ms < 1_000, do: "#{ms} ms"
  def format_duration(ms) when ms < 59_500, do: "#{round(ms / 1_000)} s"
  def format_duration(ms), do: format_wait(round(ms / 1_000) * 1_000_000)

  @doc """
  Microseconds as people read them.

      iex> Enum.map([340, 1_000, 319_600, 999_600, 1_940_000], &Phantom.Dashboard.Components.format_microseconds/1)
      ["340 µs", "1 ms", "320 ms", "1.0 s", "1.9 s"]

      iex> Enum.map([7.4, 4_541], &Phantom.Dashboard.Components.format_microseconds/1)
      ["7 µs", "4.5 ms"]

      iex> Enum.map([59_949_999, 59_950_000, 2_085_600_000], &Phantom.Dashboard.Components.format_microseconds/1)
      ["59.9 s", "1m", "34m 46s"]

      iex> Enum.map([7_845_000_000, 1_798_412_926_100_000], &Phantom.Dashboard.Components.format_microseconds/1)
      ["2h 10m", "20,814d 23h"]
  """
  def format_microseconds(us) when us < 1_000, do: "#{round(us)} µs"

  def format_microseconds(us) when us < 9_950,
    do: "#{String.trim_trailing(one_decimal(us / 1_000), ".0")} ms"

  def format_microseconds(us) when us < 999_500, do: "#{round(us / 1_000)} ms"

  def format_microseconds(us) when us < 59_950_000,
    do: "#{one_decimal(us / 1_000_000)} s"

  def format_microseconds(us), do: format_wait(round(us / 1_000_000) * 1_000_000)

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

  ## The pages on the history

  @doc "In place of a page's contents while no node that answered records calls."
  def recording_off(assigns) do
    ~H"""
    <p>Phantom isn't recording calls.</p>
    <p>Turn it on in your configuration. Calls made before then aren't shown.</p>
    <.how_to_record />
    """
  end

  @doc "How to turn on recording, to open."
  def how_to_record(assigns) do
    ~H"""
    <details>
      <summary>How to turn it on</summary>
      <pre>config :phantom_mcp_dashboard, :history, capture: true</pre>
      <p class="fine">
        Then restart the application. The history keeps the arguments of calls, except for fields with <code>redact: true</code>.
      </p>
    </details>
    """
  end

  @doc "Whether these histories have nothing to show: they're empty, and aren't recorded."
  def recording_off?(histories),
    do: not entries?(histories) and Enum.all?(histories, &is_nil(&1.recording_since))

  @doc "Whether there's an entry of any kind, such as A2A requests, which can push every call out."
  def entries?(histories), do: Enum.any?(histories, & &1.oldest_at)

  @doc "How far back each node's history goes, when that says more than the page does."
  attr :id, :string, required: true, doc: "the page's own id"
  attr :read, :map, required: true, doc: "what the page read, with its `histories`"

  def histories(assigns) do
    ~H"""
    <ul :if={histories?(@read.histories)} id={"#{@id}-history"} class="fine">
      <li :for={history <- @read.histories}>
        History on <code>{history.node}</code> {how_far(history, @read.read_at)}
      </li>
    </ul>
    """
  end

  defp histories?(histories) do
    recording = histories |> Enum.map(&(&1.recording_since != nil)) |> Enum.uniq()
    entries?(histories) or length(recording) > 1
  end

  defp how_far(%{oldest_at: nil, recording_since: nil}, _read_at), do: "isn't recorded."
  defp how_far(%{oldest_at: nil}, _read_at), do: "is empty."

  defp how_far(%{oldest_at: at, recording_since: nil}, read_at),
    do: "goes back to #{format_unix(at, read_at)}, and isn't recorded now."

  defp how_far(%{oldest_at: at, full: true}, read_at),
    do: "goes back to #{format_unix(at, read_at)}. It's full, so each new entry drops the oldest."

  defp how_far(%{oldest_at: at}, read_at), do: "goes back to #{format_unix(at, read_at)}."

  @doc """
  Which rows of a long table are shown, with buttons that send `turn_page` with where
  `to`: `previous` or `next`. Its contents name the rows.
  """
  attr :id, :string, required: true
  attr :before, :integer, required: true, doc: "how many rows are before the ones shown"
  attr :shown, :integer, required: true
  attr :total, :integer, required: true
  attr :myself, :any, required: true
  slot :inner_block, required: true

  def turn_page(%{before: before, shown: shown, total: total} = assigns) do
    assigns = assign(assigns, first?: before == 0, last?: before + shown == total)

    ~H"""
    <p :if={not (@first? and @last?)} id={@id} class="fine">
      Showing {format_number(@before + 1)}–{format_number(@before + @shown)} of {format_number(@total)} {render_slot(
        @inner_block
      )}.
      <button
        :for={{to, title, end?} <- [{"previous", "Previous", @first?}, {"next", "Next", @last?}]}
        type="button"
        class="link"
        disabled={end?}
        phx-click="turn_page"
        phx-value-to={to}
        phx-target={@myself}
      >{title}</button>
    </p>
    """
  end

  @doc "After `No calls yet`, on which nodes that is, unless it's all of them."
  def on_nodes_read(%{errors: [_ | _]}), do: " on the nodes that answered"
  def on_nodes_read(%{picked: "all"}), do: nil
  def on_nodes_read(%{picked: node}), do: " on #{node}"

  @doc "How many rows of a `list` are shown, with a button that sends `show_more` with it."
  attr :id, :string, required: true, doc: "the page's own id"
  attr :list, :string, required: true
  attr :shown, :integer, required: true
  attr :total, :integer, required: true
  attr :myself, :any, required: true

  def show_more(assigns) do
    ~H"""
    <p :if={@shown < @total} id={"#{@id}-more-#{@list}"} class="fine">
      Showing {format_number(@shown)} of {format_number(@total)}.
      <button
        type="button"
        class="link"
        phx-click="show_more"
        phx-value-list={@list}
        phx-target={@myself}
      >Show more</button>
    </p>
    """
  end

  @doc "The end of a session's ID, with a link to its calls when the page has their `path`."
  attr :ending, :string, required: true, doc: "as `HistoryReader.end_of_id/1` has it"
  attr :path, :string, required: true, doc: "where Session trace is, or nil"

  def session_id(%{ending: ending, path: path} = assigns) when ending == "" or path == nil,
    do: ~H"<code>…{@ending}</code>"

  def session_id(assigns),
    do: ~H"<.link patch={trace_path(@path, session: @ending)}><code>…{@ending}</code></.link>"

  @doc """
  Where Session trace has the calls of a session or a trace, from where that page is.

      iex> Phantom.Dashboard.Components.trace_path("/runtime/session-trace?node=all", session: "18ec759d")
      "/runtime/session-trace?node=all&session=18ec759d"
  """
  def trace_path(path, linked),
    do: path |> URI.parse() |> URI.append_query(URI.encode_query(linked)) |> URI.to_string()

  @doc "A cell's text, or a dash without one."
  attr :text, :any, required: true
  def value(%{text: nil} = assigns), do: ~H|<span class="mute">–</span>|
  def value(assigns), do: ~H"{@text}"

  @doc """
  A number with a unit in a column, or a dash without one. The unit has a width of its own, so
  that the numbers above each other end at the same place.
  """
  attr :text, :any, required: true

  def quantity(assigns) do
    {number, unit} = unit_apart(assigns.text)
    assigns = assign(assigns, number: number, unit: unit)
    ~H|<.value text={@number} /><span class="unit">{@unit}</span>|
  end

  defp unit_apart(nil), do: {nil, nil}

  defp unit_apart(text) do
    case Regex.run(~r/^(.*\d)(\D*)$/, text, capture: :all_but_first) do
      [number, unit] -> {number, unit}
      nil -> {text, nil}
    end
  end

  @doc """
  The class of a share of calls that failed: it needs a look from 10%.

      iex> Enum.map([nil, 0.09, 0.1], &Phantom.Dashboard.Components.error_level/1)
      [nil, nil, :hot]
  """
  def error_level(rate) when is_float(rate) and rate >= 0.1, do: :hot
  def error_level(_rate), do: nil

  @doc """
  How many there were a minute, with a decimal below 100.

      iex> Enum.map([0.0, 99.94, 1_240.0], &Phantom.Dashboard.Components.format_rate/1)
      ["0.0", "99.9", "1,240"]
  """
  def format_rate(rate) when rate < 100, do: :erlang.float_to_binary(rate, decimals: 1)
  def format_rate(rate), do: rate |> round() |> format_number()

  @doc """
  A share as a percentage.

      iex> Enum.map([nil, 0.0, 0.0001, 0.142, 1.0], &Phantom.Dashboard.Components.format_percent/1)
      [nil, "0%", "<0.1%", "14.2%", "100%"]
  """
  def format_percent(nil), do: nil

  def format_percent(rate) do
    case Float.round(rate * 100, 1) do
      +0.0 when rate > 0 -> "<0.1%"
      percent when percent == trunc(percent) -> "#{trunc(percent)}%"
      percent -> "#{percent}%"
    end
  end

  @doc "`format_time/2` of a time in microseconds of system time, as the history has them."
  def format_unix(microseconds, read_at),
    do: microseconds |> DateTime.from_unix!(:microsecond) |> format_time(read_at)

  @doc """
  How long before the page was read a time in microseconds was. Another node's clock can
  be ahead.

      iex> read_at = ~U[2026-12-23 14:00:00Z]
      iex> for seconds <- [-5, 34, 3_599, 7_845, 14_400, 183_600] do
      ...>   at = DateTime.to_unix(read_at, :microsecond) - seconds * 1_000_000
      ...>   Phantom.Dashboard.Components.format_age(at, read_at)
      ...> end
      ["0 s", "34 s", "59m", "2h 10m", "4h", "2d 3h"]
  """
  def format_age(microseconds, read_at),
    do: format_elapsed(DateTime.to_unix(read_at, :microsecond) - microseconds)

  @doc """
  A time that can be days long, from microseconds.

      iex> Phantom.Dashboard.Components.format_elapsed(183_600_999_000)
      "2d 3h"
  """
  def format_elapsed(microseconds) do
    seconds = max(0, div(microseconds, 1_000_000))

    case {div(seconds, 86_400), rem(div(seconds, 3_600), 24), rem(div(seconds, 60), 60)} do
      {0, 0, 0} -> "#{seconds} s"
      {0, 0, minutes} -> "#{minutes}m"
      {0, hours, 0} -> "#{hours}h"
      {0, hours, minutes} -> "#{hours}h #{minutes}m"
      {days, 0, _minutes} -> "#{format_number(days)}d"
      {days, hours, _minutes} -> "#{format_number(days)}d #{hours}h"
    end
  end

  @doc """
  How long something took that a person can take minutes over, from microseconds.

      iex> for seconds <- [-1, 40, 64, 300, 3_600, 7_845, 183_600],
      ...>     do: Phantom.Dashboard.Components.format_wait(seconds * 1_000_000)
      ["0 s", "40 s", "1m 4s", "5m", "1h", "2h 10m", "2d 3h"]
  """
  def format_wait(microseconds) when microseconds >= 86_400_000_000,
    do: format_elapsed(microseconds)

  def format_wait(microseconds) do
    seconds = max(0, div(microseconds, 1_000_000))

    case {div(seconds, 3_600), rem(div(seconds, 60), 60), rem(seconds, 60)} do
      {0, 0, seconds} -> "#{seconds} s"
      {0, minutes, 0} -> "#{minutes}m"
      {0, minutes, seconds} -> "#{minutes}m #{seconds}s"
      {hours, 0, _seconds} -> "#{hours}h"
      {hours, minutes, _seconds} -> "#{hours}h #{minutes}m"
    end
  end
end
