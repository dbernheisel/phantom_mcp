defmodule Phantom.Dashboard.Calls do
  @moduledoc """
  The dashboard's Calls page: the tools, prompts and resources that clients call, how
  often each fails and how long it takes, and the latest failures with their request
  and stack trace.

  It reads `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Calls} id="calls" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.CallDetail
  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.Page

  # A kind of failure is the outcome of its calls.
  @kinds [jsonrpc_error: "Protocol", tool_error: "Tool", exception: "Exception"]
  @kind_names ["all" | Enum.map(@kinds, fn {kind, _title} -> to_string(kind) end)]

  @rows_per_page 100
  @shown_first 5
  @shown_more 20
  @default_sorts %{rows: {"failed", :desc}, failures: {"at", :desc}}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       rows_page: nil,
       sorts: @default_sorts,
       kind: "all",
       caller: nil,
       limit: @shown_first,
       opened: MapSet.new(),
       tasks_path: nil,
       trace_path: nil
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read_again/1)}

  @impl true
  def handle_event("show_kind", %{"kind" => kind}, socket) when kind in @kind_names,
    do: {:noreply, socket |> assign(kind: kind, limit: @shown_first) |> read()}

  def handle_event("show_caller", %{"caller" => caller}, socket) do
    caller = if caller != "", do: caller
    {:noreply, socket |> assign(caller: caller, limit: @shown_first, rows_page: nil) |> read()}
  end

  def handle_event("show_more", _params, socket),
    do: {:noreply, socket |> as_shown() |> update(:limit, &(&1 + @shown_more)) |> read()}

  def handle_event("turn_page", %{"to" => to}, socket) when to in ["previous", "next"] do
    %{rows_page: page, selected: selected, calls: calls} = socket.assigns
    {page, _last} = rows_page(page, selected, if(calls.ok?, do: calls.result.rows, else: []))
    page = if to == "next", do: page + 1, else: page - 1
    {:noreply, assign(socket, rows_page: {selected, page})}
  end

  def handle_event("sort_rows", %{"by" => by}, socket) do
    socket = socket |> as_shown() |> Page.toggle_sort(:rows, by) |> assign(rows_page: nil)
    {:noreply, read(socket)}
  end

  def handle_event("sort_failures", %{"by" => by}, socket),
    do: {:noreply, socket |> as_shown() |> Page.toggle_sort(:failures, by) |> read()}

  def handle_event("toggle_failure", %{"failure" => id}, socket) do
    opened = socket.assigns.opened

    opened =
      if id in opened, do: MapSet.delete(opened, id), else: MapSet.put(opened, id)

    {:noreply, assign(socket, opened: opened)}
  end

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read_again/1)}

  defp read_again(socket), do: socket |> as_shown() |> read()

  # After a read fails, the page still shows the calls of the one before.
  defp as_shown(%{assigns: %{calls: %{ok?: true, failed: failed, result: shown}}} = socket)
       when failed != nil,
       do: assign(socket, Map.take(shown, [:kind, :caller, :limit, :sorts]))

  defp as_shown(socket), do: socket

  defp read(%{assigns: %{kind: kind, limit: limit, sorts: sorts} = assigns} = socket) do
    # Node is a column of the failures only while all nodes show.
    shown = %{selected: assigns.selected, sort: sorts.failures}
    sorts = %{sorts | failures: Page.sort(shown, @default_sorts.failures)}
    args = %{"kind" => kind, "limit" => limit, "sorts" => sorts, "caller" => assigns.caller}
    Page.read(socket, :calls, &CallReader.read/2, args)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, another?: another_caller?(assigns))

    ~H"""
    <div>
      <.page
        :let={calls}
        id={@id}
        title="Calls"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@calls}
      >
        <:meta :let={calls}>
          <span :if={calls.total > 0 and !@another?}>{count(calls.total, "call", "calls")}</span>
        </:meta>
        <:controls>
          <.caller_picker
            :if={@calls.ok?}
            id={@id}
            callers={@calls.result.callers}
            picked={if @calls.loading, do: @caller, else: @calls.result.caller}
            myself={@myself}
          />
        </:controls>
        <div :if={@another?} role="status" class="loading"><span>Loading…</span></div>
        <.no_calls :if={calls.total == 0 and calls.caller == nil} calls={calls} />
        <p :if={calls.total == 0 and calls.caller != nil and !@another?}>
          No calls from this caller{on_nodes_read(Map.put(calls, :picked, @selected))}.
        </p>
        <p :if={(calls.total > 0 and calls.caller != nil and @trace_path) && !@another?}>
          <.link patch={trace_path(@trace_path, caller: calls.caller)}>Show these in order</.link>
        </p>
        <%= if calls.total > 0 and !@another? do %>
          <.by_name
            id={@id}
            calls={calls}
            page={rows_page(@rows_page, @selected, calls.rows)}
            tasks_path={@tasks_path}
            myself={@myself}
          />
          <.failures
            id={@id}
            calls={calls}
            kind={if @calls.loading, do: @kind, else: calls.kind}
            opened={@opened}
            all_nodes?={@selected == "all"}
            trace_path={@trace_path}
            myself={@myself}
          />
        <% end %>
        <.histories id={@id} read={calls} />
      </.page>
    </div>
    """
  end

  ## Whose calls

  # Those of the caller picked before don't show as this one's while the page reads.
  defp another_caller?(%{calls: %{ok?: true, loading: loading, result: shown}, caller: caller}),
    do: loading != nil and shown.caller != caller

  defp another_caller?(_unread), do: false

  defp caller_picker(%{callers: callers, picked: nil} = assigns) when length(callers) < 2,
    do: ~H""

  defp caller_picker(assigns) do
    ~H"""
    <form id={"#{@id}-caller"} phx-change="show_caller" phx-target={@myself}>
      <label>
        Caller
        <select name="caller">
          <option value="" selected={@picked == nil}>All</option>
          <option :for={caller <- @callers} value={caller.id} selected={caller.id == @picked}>
            {caller.name} ({format_number(caller.calls)})
          </option>
          <option
            :if={@picked != nil and not Enum.any?(@callers, &(&1.id == @picked))}
            value={@picked}
            selected
          >
            No longer in the history
          </option>
        </select>
      </label>
    </form>
    """
  end

  ## Without calls

  # The page names the nodes that didn't answer, which is all there is to say when
  # none did.
  defp no_calls(%{calls: %{histories: []}} = assigns), do: ~H""

  defp no_calls(assigns) do
    since = for %{recording_since: since} when since != nil <- assigns.calls.histories, do: since

    assigns =
      assign(assigns,
        since: Enum.max(since, fn -> nil end),
        entries?: entries?(assigns.calls.histories)
      )

    ~H"""
    <%= if @since do %>
      <p>
        No calls {if @entries?, do: "in the history", else: "yet"}{if @calls.errors != [],
          do: " on the nodes that answered"}.
        Phantom has recorded since {format_unix(@since, @calls.read_at)} UTC.
      </p>
      <p class="fine">
        {if @entries?, do: "It has only other entries, such as A2A requests."} A call shows here after it finishes.
      </p>
    <% else %>
      <.recording_off />
    <% end %>
    """
  end

  ## The calls

  # Of the node picked, as another's rows start at the first page. A read can have
  # fewer rows than the one before.
  defp rows_page(picked, node, rows) do
    last = max(1, ceil(length(rows) / @rows_per_page))

    case picked do
      {^node, page} -> {page |> max(1) |> min(last), last}
      _first -> {1, last}
    end
  end

  defp by_name(%{calls: %{rows: all}, page: {page, _last}} = assigns) do
    before = (page - 1) * @rows_per_page
    assigns = assign(assigns, rows: Enum.slice(all, before, @rows_per_page), before: before)

    ~H"""
    <div class="scroll">
      <table id={"#{@id}-by-name"}>
        <thead>
          <tr class="over">
            <th colspan="3"></th>
            <th colspan="3">Failed by</th>
            <th colspan="3">Took</th>
            <th></th>
          </tr>
          <tr>
            <.sort_headers
              sort={@calls.sorts.rows}
              event="sort_rows"
              myself={@myself}
              columns={
                [{"name", "Call", nil}, {"calls", "Calls", "num"}, {"failed", "Failed", "num"}] ++
                  for({kind, title} <- kinds(), do: {to_string(kind), title, "num"}) ++
                  for(percentile <- ~w[p50 p95 p99], do: {percentile, percentile, "num"}) ++
                  [{"last_failure", "Last error, UTC", "last"}]
              }
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="wrap">
              <code>{row.name || row.method}</code>
              <small :if={row.name}>{row.method}</small>
              <small :if={row.asked > 0}>
                <.asked path={row.elicited && @tasks_path} />, {count(row.asked, "call", "calls")}
              </small>
            </td>
            <td class="num">{format_number(row.calls)}</td>
            <td class={["num", error_level(row.error_rate)]}>
              <.value text={format_percent(row.error_rate)} />
            </td>
            <td :for={{kind, _title} <- kinds()} class="num">
              <.value text={failed_by(row.failed[kind])} />
            </td>
            <td :for={us <- [row.p50, row.p95, row.p99]} class="num">
              <.quantity text={us && format_microseconds(us)} />
            </td>
            <td class="last">
              <.value text={row.last_failure && in_short(row.last_failure)} />
              <small :if={row.last_failure}>{format_unix(row.last_failure.at, @calls.read_at)}</small>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.turn_page
      id={"#{@id}-rows"}
      before={@before}
      shown={length(@rows)}
      total={length(@calls.rows)}
      myself={@myself}
    >
      tools, prompts and resources
    </.turn_page>
    """
  end

  defp asked(%{path: path} = assigns) when path in [nil, false],
    do: ~H"Asked the client a question"

  defp asked(assigns), do: ~H|<.link patch={@path}>Asked the client a question</.link>|

  ## The failures

  defp failures(assigns) do
    %{calls: %{failed: failed}, kind: kind} = assigns
    all = failed |> Map.values() |> Enum.sum()

    kinds = [
      {"all", "All", all}
      | for({kind, title} <- @kinds, do: {to_string(kind), title, failed[kind]})
    ]

    {_kind, _title, of_kind} = List.keyfind!(kinds, kind, 0)
    assigns = assign(assigns, all: all, kinds: kinds, of_kind: of_kind)

    ~H"""
    <h2 class="title">
      Recent failures
      <span
        :if={@all > 0}
        id={"#{@id}-failures-kind"}
        class="seg"
        role="group"
        aria-label="Kind of failure"
      >
        <button
          :for={{kind, title, failed} <- @kinds}
          type="button"
          aria-pressed={to_string(kind == @kind)}
          phx-click="show_kind"
          phx-value-kind={kind}
          phx-target={@myself}
        >
          {title} {format_number(failed)}
        </button>
      </span>
    </h2>
    <%= cond do %>
      <% @all == 0 -> %>
        <p>{none_failed(@calls.total)}</p>
      <% @calls.kind != @kind -> %>
        <div role="status" class="loading"><span>Loading…</span></div>
      <% @calls.failures == [] -> %>
        <p>No failures of this kind.</p>
      <% true -> %>
        <div class="scroll">
          <table id={"#{@id}-failures"}>
            <thead>
              <tr>
                <.sort_headers
                  sort={@calls.sorts.failures}
                  event="sort_failures"
                  myself={@myself}
                  columns={
                    [
                      {"at", "Time, UTC", nil},
                      {"kind", "Failed by", nil},
                      {"name", "Call", nil},
                      {"what", "What happened", nil}
                    ] ++ if(@all_nodes?, do: [{"node", "Node", nil}], else: [])
                  }
                />
              </tr>
            </thead>
            <tbody :for={failure <- @calls.failures}>
              <tr class={failure.id in @opened && "open"}>
                <td>
                  <button
                    type="button"
                    class="row"
                    aria-expanded={to_string(failure.id in @opened)}
                    aria-controls={"#{@id}-failure-#{failure.id}"}
                    phx-click="toggle_failure"
                    phx-value-failure={failure.id}
                    phx-target={@myself}
                  >{format_unix(failure.at, @calls.read_at)}</button>
                </td>
                <td>{kinds()[failure.outcome]}</td>
                <td class="wrap"><code>{failure.name || failure.method}</code></td>
                <td class="wrap"><.what_happened failure={failure} /></td>
                <td :if={@all_nodes?}><code>{failure.node}</code></td>
              </tr>
              <tr :if={failure.id in @opened} class="more" id={"#{@id}-failure-#{failure.id}"}>
                <td colspan={if @all_nodes?, do: 5, else: 4}>
                  <.failure failure={failure} trace_path={@trace_path} />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <.more shown={length(@calls.failures)} failed={@of_kind} myself={@myself} />
    <% end %>
    """
  end

  defp more(assigns) do
    ~H"""
    <p :if={@shown < @failed} class="fine">
      Showing {format_number(@shown)} of {format_number(@failed)}.
      <button type="button" class="link" phx-click="show_more" phx-target={@myself}>Show more</button>
    </p>
    """
  end

  defp what_happened(%{failure: %{outcome: :exception}} = assigns),
    do: ~H"<code>{@failure.error_class}</code>"

  defp what_happened(%{failure: %{error_message: "" <> _}} = assigns) do
    ~H"""
    <%= if @failure.outcome == :jsonrpc_error do %>
      {in_short(@failure)}:
    <% end %>
    {first_line(@failure)}
    """
  end

  defp what_happened(%{failure: %{outcome: :tool_error, response_size: size}} = assigns)
       when is_integer(size),
       do: ~H|The tool answered with an error, {count(@failure.response_size, "byte", "bytes")}|

  defp what_happened(%{failure: %{outcome: :tool_error}} = assigns),
    do: ~H"The tool answered with an error"

  defp what_happened(assigns), do: ~H"{in_short(@failure)}"

  defp failure(assigns) do
    ~H"""
    <div class="detail">
      <dl class="facts">
        <dt :if={@failure.duration_us}>Took</dt>
        <dd :if={@failure.duration_us}>{format_microseconds(@failure.duration_us)}</dd>
        <dt :if={@failure.client}>Client</dt>
        <dd :if={@failure.client}>{@failure.client}</dd>
        <dt :if={@failure.session}>Session</dt>
        <dd :if={@failure.session}><.session ending={@failure.session} path={@trace_path} /></dd>
        <dt :if={@failure.trace_id}>Trace</dt>
        <dd :if={@failure.trace_id}>
          <.trace_id id={@failure.trace_id} path={@trace_path} /> {trace_origin(@failure.trace_origin)}
        </dd>
        <dt :if={@failure.caller}>Caller</dt>
        <dd :if={@failure.caller}>
          <.link :if={@trace_path} patch={trace_path(@trace_path, caller: @failure.caller.id)}>{@failure.caller.name}</.link>
          <span :if={!@trace_path}>{@failure.caller.name}</span>
        </dd>
      </dl>
      <.error_message call={@failure} />
      <.request :if={@failure.request} call={@failure} />
      <.exception call={@failure} />
    </div>
    """
  end

  ## In words

  defp kinds, do: @kinds

  defp failed_by(0), do: nil
  defp failed_by(calls), do: format_number(calls)

  defp none_failed(1), do: "The only call didn't fail."
  defp none_failed(total), do: "None of the #{format_number(total)} calls failed."

  defp session(%{ending: :none} = assigns), do: ~H"None: this client doesn't keep one"
  defp session(assigns), do: ~H"<.session_id ending={@ending} path={@path} />"

  defp trace_id(assigns) do
    assigns = assign(assigns, ending: HistoryReader.given(HistoryReader.end_of_id(assigns.id)))

    ~H"""
    <.link :if={@path && @ending} patch={trace_path(@path, trace: @ending)}><code>{@id}</code></.link>
    <code :if={!@path || !@ending}>{@id}</code>
    """
  end
end
