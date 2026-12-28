defmodule Phantom.Dashboard.Processes do
  @moduledoc """
  The dashboard's Processes page: the busiest processes, and any one of them in
  detail. A process with a registered name is shown on every node side by side.

  It never shows a process's state or messages. It shows a label as it is.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Processes} id="processes" />

  To draw maps too, give it `map_script`, as the
  [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
  shows. Only in the dashboard do a process's group leader and those around it link to
  their own pages. Give it `runtime_opts` to read with options of
  `Phantom.Tools.Runtime`, such as `runtime_opts={[max_rows: 500]}` to list
  more than 100.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components
  import Phantom.Dashboard.Flowchart, only: [flowchart: 1]

  alias Phantom.Dashboard.Flowchart
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Tools.Runtime

  @orders [
    {"message_queue_len", "Messages waiting", "messages waiting", "fewest"},
    {"memory", "Memory", "memory", "least"},
    {"total_heap_size", "Heap (words)", "heap", "least"},
    {"reductions", "Reductions", "reductions", "fewest"}
  ]
  @order_names Enum.map(@orders, &elem(&1, 0))

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       process: nil,
       live_view: nil,
       name: nil,
       view: "table",
       sort: {hd(@order_names), :desc},
       map_script: nil,
       base_path: nil,
       kept_order: nil
     )}
  end

  @impl true
  # The dashboard keeps the order for when the reader comes back from another page. While
  # this one is open, its own is the latest.
  def update(%{kept_order: {_by, _direction} = sort} = assigns, socket)
      when not is_map_key(socket.assigns, :selected),
      do: {:ok, assigns |> Map.put(:sort, sort) |> Page.update(socket, &read/1)}

  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("sort", %{"by" => by}, socket) when by in @order_names do
    sort = toggle_sort(socket.assigns.sort, by)
    if socket.assigns.kept_order, do: send(self(), {:runtime_process_order, sort})
    {:noreply, socket |> assign(sort: sort) |> read()}
  end

  def handle_event("show", %{"view" => view}, socket) when view in ~w[table map],
    do: {:noreply, socket |> assign(view: view) |> read()}

  def handle_event("open_process", %{"process" => process, "node" => node}, socket),
    do: {:noreply, Page.update(%{process: process, selected: node}, socket, &read/1)}

  def handle_event("close_process", _params, socket),
    do: {:noreply, Page.update(%{process: nil, live_view: nil, name: nil}, socket, &read/1)}

  # Alone in a host's LiveView. The dashboard gets this itself, to keep the name in the address.
  def handle_event("find_processes", params, socket),
    do: {:noreply, Page.update(%{name: name(params)}, socket, &read/1)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{process: nil, view: "table", sort: sort} = assigns} = socket) do
    args = assigns |> listed() |> Map.put("direction", to_string(elem(sort, 1)))
    Page.read(socket, :processes, &read_processes(&1, &2, sort), args)
  end

  # The busiest, whichever way the table is sorted.
  defp read(%{assigns: %{process: nil, view: "map"} = assigns} = socket),
    do: Page.read(socket, :busiest, &ProcessReader.busiest/2, listed(assigns), keep: false)

  # Another column of the same process shows what was read until it's read again.
  defp read(%{assigns: %{process: process, read: read}} = socket) do
    keep? = match?({_node, ^process, _find, _live_view, _name, _port, _table}, read)
    args = %{"process" => process}
    Page.read(socket, :detail, &ProcessReader.on_each_node/2, args, keep: keep?)
  end

  defp listed(%{sort: {by, _direction}, live_view: live_view, name: name}),
    do: %{"order_by" => by, "live_view" => live_view, "name" => name}

  @doc false
  # The part of a name to find, or nil for every process.
  def name(%{"name" => "" <> name}) do
    case String.trim(name) do
      "" -> nil
      name -> name
    end
  end

  def name(_params), do: nil

  # With its sort, for the rows to keep until they're read in another.
  defp read_processes(args, opts, sort) do
    with {:ok, result} <- args |> Runtime.processes(opts) |> Page.without_count_note(),
         do: {:ok, Map.put(result, :sort, sort)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <%= cond do %>
        <% @process -> %>
          <.detail {assigns} />
        <% @view == "map" -> %>
          <.busiest {assigns} />
        <% true -> %>
          <.processes {assigns} />
      <% end %>
    </div>
    """
  end

  ## The table

  defp processes(assigns) do
    ~H"""
    <.page
      :let={result}
      id={@id}
      title={title(@live_view)}
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@processes}
    >
      <:meta :let={result}>
        <span :if={result.rows != []}>
          {top(result, "process", "processes")}, {first(result.sort)} first
        </span>
      </:meta>
      <:controls>
        <.all_processes :if={@live_view || @name} target={@picker_target} />
        <.view_picker :if={@map_script} view={@view} myself={@myself} />
      </:controls>
      <:filter><.name_form id={@id} name={@name} target={@picker_target} /></:filter>
      <.none :if={none?(@live_view || @name, result)} live_view={@live_view} name={@name} />
      <div :if={result.rows != []} class="scroll">
        <table>
          <thead>
            <tr>
              <th>Process</th>
              <th>Application</th>
              <th :if={@selected == "all"}>Node</th>
              <.sort_header
                :for={{by, title, _noun, _fewest} <- orders()}
                by={by}
                sort={result.sort}
                myself={@myself}
                class="num"
              >
                {title}
              </.sort_header>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- result.rows}>
              <td class="wrap">
                <button
                  type="button"
                  class="link"
                  phx-click="open_process"
                  phx-value-process={ProcessReader.ref(row)}
                  phx-value-node={row.node}
                  phx-target={@picker_target}
                >
                  <code>{ProcessReader.label_first(row, ProcessReader.ref(row))}</code>
                </button>
              </td>
              <td>{row.application}</td>
              <td :if={@selected == "all"}>{row.node}</td>
              <td class={["num", queue_level(row.message_queue_len)]}>
                {format_number(row.message_queue_len)}
              </td>
              <td class="num"><.quantity text={format_bytes(row.memory)} /></td>
              <td class="num"><.quantity text={format_rounded(row.total_heap_size)} /></td>
              <td class="num"><.quantity text={format_rounded(row.reductions)} /></td>
            </tr>
          </tbody>
        </table>
      </div>
    </.page>
    """
  end

  defp title(nil), do: "Processes"
  defp title(live_view), do: live_view

  defp name_form(assigns) do
    ~H"""
    <form id={"#{@id}-find"} class="find" phx-submit="find_processes" phx-target={@target}>
      <label for={"#{@id}-find-name"}>Name contains</label>
      <input
        id={"#{@id}-find-name"}
        type="text"
        name="name"
        value={@name}
        autocomplete="off"
        autocapitalize="off"
        spellcheck="false"
      />
      <button type="submit">Find</button>
    </form>
    """
  end

  # By the total: the map also has no rows when no messages are waiting.
  defp none?(nil, _result), do: false
  defp none?(_live_view_or_name, result), do: result.total == 0 and result.errors == []

  defp none(%{name: nil} = assigns) do
    ~H"""
    <p>No process is running this LiveView.</p>
    """
  end

  defp none(assigns) do
    ~H"""
    <p>
      No process {if @live_view, do: "of this LiveView "}has “{@name}” in its label, registered name or initial call.
    </p>
    """
  end

  defp all_processes(assigns) do
    ~H"""
    <button type="button" phx-click="close_process" phx-target={@target}>All processes</button>
    """
  end

  defp orders, do: @orders

  for {by, _title, noun, fewest} <- @orders do
    defp order_noun(unquote(by)), do: unquote(noun)
    defp first({unquote(by), :asc}), do: unquote("#{fewest} #{noun}")
    defp first({unquote(by), :desc}), do: unquote("most #{noun}")
  end

  ## The map

  defp busiest(assigns) do
    ~H"""
    <.page
      :let={result}
      id={@id}
      title={title(@live_view)}
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@busiest}
    >
      <:meta :let={result}>
        <span :if={result.rows != []}>
          The {length(result.rows)} with the most {order_noun(elem(@sort, 0))}, and who monitors them
        </span>
      </:meta>
      <:controls>
        <.all_processes :if={@live_view || @name} target={@picker_target} />
        <.view_picker view={@view} myself={@myself} />
      </:controls>
      <:filter><.name_form id={@id} name={@name} target={@picker_target} /></:filter>
      <.none :if={none?(@live_view || @name, result)} live_view={@live_view} name={@name} />
      <p :if={result.rows == [] and result.errors == [] and not none?(@live_view || @name, result)}>
        The map is empty because no process here has messages waiting. It draws the 5 processes
        with the most of the column the table is sorted by, now Messages waiting. To fill the
        map, sort the table by Memory, Heap (words) or Reductions.
      </p>
      <.map
        :if={result.rows != []}
        id={@id}
        rows={result.rows}
        order_by={elem(@sort, 0)}
        grouped_by={:node}
        script={@map_script}
        base_path={nil}
      />
    </.page>
    """
  end

  ## One process

  defp detail(assigns) do
    ~H"""
    <.page
      :let={result}
      id={@id}
      title={process_title(@process, @detail)}
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      picker={!ProcessReader.pid?(@process)}
      myself={@myself}
      result={@detail}
    >
      <:controls>
        <.all_processes target={@picker_target} />
      </:controls>
      <div class="scroll">
        <table class="matrix">
          <thead>
            <tr>
              <td></td>
              <th
                :for={node <- result.nodes}
                scope="col"
                class={drawn?(result, node) && "sel"}
                aria-current={drawn?(result, node) && "true"}
              >
                <button
                  type="button"
                  class="link"
                  phx-click="select_node"
                  phx-value-node={node}
                  phx-target={@picker_target}
                >
                  <code>{node}</code>
                </button>
              </th>
            </tr>
          </thead>
          <tbody>
            <tr>
              <th scope="row">Health</th>
              <td
                :for={{node, row} <- columns(result)}
                class={[
                  drawn?(result, node) && "sel",
                  if(row, do: queue_level(row.message_queue_len), else: "mute")
                ]}
              >
                {health(row, node, result)}
              </td>
            </tr>
            <tr :for={{heading, value} <- facts(@base_path)}>
              <th scope="row">{heading}</th>
              <td
                :for={{node, row} <- columns(result)}
                class={[
                  drawn?(result, node) && "sel",
                  row && heading == "Messages waiting" && queue_level(row.message_queue_len)
                ]}
              >
                {row && value.(row)}
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <.around
        :if={result.drawn}
        id={@id}
        row={result.drawn}
        script={@map_script}
        base_path={@base_path}
      />
      <p :if={!result.drawn && result.absent != []}>
        {@process} isn't running on {Enum.join(result.absent, ", ")}.
      </p>
    </.page>
    """
  end

  # Processes of one name can have another label on each node.
  defp process_title(process, %{ok?: true, result: %{rows: rows}}) do
    case Enum.uniq_by(rows, & &1[:label]) do
      [%{label: "" <> _} = row] -> ProcessReader.name(row)
      _unlabeled_or_different -> process
    end
  end

  defp process_title(process, _unread), do: process

  defp drawn?(result, node), do: match?(%{node: ^node}, result.drawn)

  defp columns(result),
    do: for(node <- result.nodes, do: {node, Enum.find(result.rows, &(&1.node == node))})

  defp health(nil, node, result) do
    case Enum.find(result.errors, &(&1.node == node)) do
      %{error: error} ->
        unread(error)

      nil ->
        if node in result.too_large, do: "Too large to show", else: "Not running here"
    end
  end

  defp health(row, _node, _result) do
    case queue_level(row.message_queue_len) do
      :hot -> "Act now: messages are piling up"
      :warn -> "Soon: messages are waiting"
      nil -> "Fine"
    end
  end

  defp facts(base_path) do
    [
      {"Messages waiting", &format_number(&1.message_queue_len)},
      {"Memory", &format_bytes(&1.memory)},
      {"Status", & &1.status},
      {"Running", &code(&1.current_function)},
      {"Monitored by", &processes_count(&1.monitored_by)},
      {"Process", &code(&1.pid)},
      {"Label", &code(&1.label)},
      {"Application", & &1.application},
      {"Reductions", &format_rounded(&1.reductions)},
      {"Group leader", &leader(&1, base_path)},
      {"Stack size", &count(&1.stack_size, "word", "words")},
      {"Garbage collection", &garbage_collection(&1.garbage_collection)},
      {"Error handler", &code(&1.error_handler)},
      {"Suspending", &processes_count(&1.suspending)}
    ]
  end

  defp code(text) do
    assigns = %{text: text}
    ~H"<code :if={@text}>{@text}</code>"
  end

  # With its pid, which one with a name isn't opened by.
  defp leader(%{leader: leader} = row, base_path) do
    assigns = %{
      leader: leader,
      base_path: base_path,
      pid: if(leader.kind == :named, do: ProcessReader.local_pid(row.group_leader))
    }

    ~H"<.member_link member={@leader} base_path={@base_path} /> <code :if={@pid}>{@pid}</code>"
  end

  defp processes_count(list), do: count(length(Enum.uniq(list)), "process", "processes")

  defp garbage_collection(gc) do
    "minor #{format_number(gc.minor_gcs)}, full sweep after #{format_number(gc.fullsweep_after)}"
  end

  ## Around it

  defp around(assigns) do
    ~H"""
    <h2>Around it on {@row.node}</h2>
    <.map
      :if={@script}
      id={@id}
      rows={[@row]}
      order_by="message_queue_len"
      grouped_by={nil}
      script={@script}
      base_path={@base_path}
    />
    <p :if={@row.around == []}>{in_words(@row)}</p>
    <div :if={@row.around != []} class="scroll">
      <table id={"#{@id}-around"} class="matrix">
        <tbody>
          <tr :for={{heading, members, more} <- members(@row)}>
            <th scope="row">{heading}</th>
            <td phx-no-format><%= for {member, index} <- Enum.with_index(members) do %>{if index > 0, do: ", "}<.member_link member={member} base_path={@base_path} /><% end %>{if more > 0, do: " and #{format_number(more)} more"}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp map(assigns) do
    ~H"""
    <.flowchart
      id={"#{@id}-map"}
      source={source(@rows, @order_by, @grouped_by, @base_path)}
      label={Enum.map_join(@rows, " ", &"#{ProcessReader.name(&1)} on #{&1.node}: #{in_words(&1)}")}
      script={@script}
      links={@base_path != nil}
    />
    <ul class="legend">
      <li>
        <i class="link" aria-hidden="true"></i>
        Linked, solid line: when one crashes, the other exits too, unless it traps exits. An arrow
        leads from a supervisor to its child.
      </li>
      <li>
        <i class="apart" aria-hidden="true"></i>
        Not linked, dashed line: it only monitors the other, or is monitored, which is how a caller
        waits for a reply. A crash doesn't spread.
      </li>
    </ul>
    """
  end

  # Inside its node, unless it's the one process that the page says the node of.
  defp source(rows, order_by, grouped_by, base_path) do
    {boxes, edges} =
      rows
      |> Enum.with_index(&boxes(&1, "p#{&2}", order_by, grouped_by && &1.node, base_path))
      |> Enum.unzip()

    Flowchart.source(List.flatten(boxes), List.flatten(edges))
  end

  defp boxes(row, id, order_by, group, base_path) do
    box = %{
      id: id,
      lines: ProcessReader.name_lines(row) ++ [measure(row, order_by)],
      level: queue_level(row.message_queue_len),
      group: group
    }

    # The one process of the page has each of those around it apart.
    {boxes, edges} =
      row
      |> Map.get(:drawn, row.around)
      |> Enum.with_index(fn group, index ->
        other = "#{id}_#{index}"
        href = group.only && member_path(group.only, base_path)
        tie = tie(group.relations)
        box = %{id: other, lines: lines(group), group: box.group, href: href, tie: tie}
        {box, Enum.map(group.relations, &edge(&1, id, other))}
      end)
      |> Enum.unzip()

    {[box | boxes], edges}
  end

  # A supervisor is linked to its children too. One that's both linked and monitored is linked.
  defp tie(relations) do
    if Enum.all?(relations, &(&1 in [:monitored_by, :monitors])), do: :apart, else: :link
  end

  defp measure(row, "memory"), do: format_bytes(row.memory)
  defp measure(row, "total_heap_size"), do: "#{format_rounded(row.total_heap_size)} words of heap"
  defp measure(row, "reductions"), do: "#{format_rounded(row.reductions)} reductions"

  defp measure(row, "message_queue_len"),
    do: count(row.message_queue_len, "message waiting", "messages waiting")

  defp edge(:supervised_by, process, other), do: {other, :supervises, process}
  defp edge(:monitored_by, process, other), do: {other, :monitors, process}
  defp edge(relation, process, other), do: {process, relation, other}

  defp lines(%{only: %{lines: lines}}), do: lines
  defp lines(%{kind: :named, name: name}), do: [name]
  defp lines(%{kind: :unnamed, only: %{id: id}} = group), do: [group.name, id]
  defp lines(%{kind: :port, only: %{id: id}}), do: [id]

  defp lines(%{kind: :unnamed} = group),
    do: [group.name, count(group.count, "process", "processes")]

  defp lines(%{kind: :port, count: count}), do: [count(count, "port", "ports")]

  defp lines(%{kind: :unread, only: %{open: {:process, pid}}}),
    do: ["1 process that couldn't be read", pid]

  defp lines(%{kind: :unread, count: count}),
    do: [count(count, "process", "processes") <> " that couldn't be read"]

  defp lines(%{kind: :more, count: count}),
    do: [count(count, "more process", "more processes")]

  @relations [
    supervised_by: "Supervised by",
    supervises: "Supervises",
    monitored_by: "Monitored by",
    linked: "Linked to",
    monitors: "Monitors"
  ]

  defp members(row) do
    for {relation, heading} <- @relations,
        members = Enum.filter(row.members, &(relation in &1.relations)),
        more = Map.get(row.more, relation, 0),
        members != [] or more > 0,
        do: {heading, members, more}
  end

  defp in_words(%{around: []}), do: "Nothing is linked to it, monitors it or supervises it."

  defp in_words(%{around: around}) do
    for {relation, words} <- @relations,
        [_ | _] = groups <- [Enum.filter(around, &(relation in &1.relations))] do
      "#{words} #{Enum.map_join(groups, ", ", &words/1)}."
    end
    |> Enum.join(" ")
  end

  defp words(%{only: %{lines: _lines, label: label}}), do: label
  defp words(group), do: group |> lines() |> Enum.join(", ")
end
