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

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.CallReader
  alias Phantom.Dashboard.Page

  # A kind of failure is the outcome of its calls.
  @kinds [jsonrpc_error: "Protocol", tool_error: "Tool", exception: "Exception"]
  @kind_names ["all" | Enum.map(@kinds, fn {kind, _title} -> to_string(kind) end)]

  @rows_per_page 100
  @shown_first 5
  @shown_more 20

  @high_error_rate 0.1

  @masked "**redacted**"

  # What Phantom calls each JSON-RPC error. A handler can answer with others.
  @error_names %{
    -32700 => "Parse error",
    -32603 => "Internal error",
    -32602 => "Invalid params",
    -32601 => "Method not found",
    -32600 => "Invalid request",
    -32027 => "Callback endpoint error",
    -32026 => "Unsupported",
    -32025 => "Resource exhausted",
    -32024 => "Forbidden",
    -32023 => "Not found",
    -32022 => "Unsupported protocol version",
    -32021 => "Missing client capability",
    -32020 => "Header mismatch",
    -32002 => "Resource not found"
  }

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       rows_page: nil,
       kind: "all",
       limit: @shown_first,
       opened: MapSet.new(),
       tasks_path: nil
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read_again/1)}

  @impl true
  def handle_event("show_kind", %{"kind" => kind}, socket) when kind in @kind_names,
    do: {:noreply, socket |> assign(kind: kind, limit: @shown_first) |> read()}

  def handle_event("show_more", _params, socket),
    do: {:noreply, socket |> as_shown() |> update(:limit, &(&1 + @shown_more)) |> read()}

  def handle_event("turn_page", %{"to" => to}, socket) when to in ["previous", "next"] do
    %{rows_page: page, selected: selected, calls: calls} = socket.assigns
    {page, _last} = rows_page(page, selected, if(calls.ok?, do: calls.result.rows, else: []))
    page = if to == "next", do: page + 1, else: page - 1
    {:noreply, assign(socket, rows_page: {selected, page})}
  end

  def handle_event("toggle_failure", %{"failure" => id}, socket) do
    opened = socket.assigns.opened

    opened =
      if id in opened, do: MapSet.delete(opened, id), else: MapSet.put(opened, id)

    {:noreply, assign(socket, opened: opened)}
  end

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read_again/1)}

  defp read_again(socket), do: socket |> as_shown() |> read()

  # After a read fails, the page still shows the failures of the one before.
  defp as_shown(%{assigns: %{calls: %{ok?: true, failed: failed, result: shown}}} = socket)
       when failed != nil,
       do: assign(socket, kind: shown.kind, limit: shown.limit)

  defp as_shown(socket), do: socket

  defp read(%{assigns: %{kind: kind, limit: limit}} = socket),
    do: Page.read(socket, :calls, &CallReader.read/2, %{"kind" => kind, "limit" => limit})

  @impl true
  def render(assigns) do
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
          <span :if={calls.total > 0}>{count(calls.total, "call", "calls")}</span>
        </:meta>
        <.no_calls :if={calls.total == 0} calls={calls} />
        <%= if calls.total > 0 do %>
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
            myself={@myself}
          />
        <% end %>
        <.histories :if={histories?(calls)} id={@id} calls={calls} />
      </.page>
    </div>
    """
  end

  ## Without calls

  # The page names the nodes that didn't answer, which is all there is to say when
  # none did.
  defp no_calls(%{calls: %{histories: []}} = assigns), do: ~H""

  defp no_calls(assigns) do
    since = for %{recording_since: since} when since != nil <- assigns.calls.histories, do: since
    assigns = assign(assigns, since: Enum.max(since, fn -> nil end))

    ~H"""
    <%= if @since do %>
      <p>
        No calls {if entries?(@calls), do: "in the history", else: "yet"}{if @calls.errors != [],
          do: " on the nodes that answered"}.
        Phantom has recorded since {time(@since, @calls.read_at)} UTC.
      </p>
      <p class="fine">
        {if entries?(@calls), do: "It has only other entries, such as A2A requests."} A call shows here after it finishes.
      </p>
    <% else %>
      <p>Phantom isn't recording calls.</p>
      <p>Turn it on in your configuration. Calls made before then aren't shown.</p>
      <details>
        <summary>How to turn it on</summary>
        <pre>config :phantom_mcp_dashboard, :history, capture: true</pre>
        <p class="fine">
          Then restart the application. The history keeps the arguments of calls, except for fields with <code>redact: true</code>.
        </p>
      </details>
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

  defp by_name(%{calls: %{rows: all}, page: {page, last}} = assigns) do
    before = (page - 1) * @rows_per_page
    rows = Enum.slice(all, before, @rows_per_page)

    assigns =
      assign(assigns,
        rows: rows,
        first?: page == 1,
        last?: page == last,
        shown: "#{format_number(before + 1)}–#{format_number(before + length(rows))}"
      )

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
            <th>Call</th>
            <th class="num">Calls</th>
            <th class="num" aria-sort="descending">Failed</th>
            <th :for={{_kind, title} <- kinds()} class="num">{title}</th>
            <th class="num">p50</th>
            <th class="num">p95</th>
            <th class="num">p99</th>
            <th class="last">Last error, UTC</th>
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
            <td class={["num", (row.error_rate || 0) >= high_error_rate() && "hot"]}>
              <.value text={percent(row.error_rate)} />
            </td>
            <td :for={{kind, _title} <- kinds()} class="num">
              <.value text={failed_by(row.failed[kind])} />
            </td>
            <td :for={us <- [row.p50, row.p95, row.p99]} class="num">
              <.value text={us && format_microseconds(us)} />
            </td>
            <td class="last">
              <.value text={row.last_failure && in_short(row.last_failure)} />
              <small :if={row.last_failure}>{time(row.last_failure.at, @calls.read_at)}</small>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <p :if={not (@first? and @last?)} id={"#{@id}-rows"} class="fine">
      Showing {@shown} of {format_number(length(@calls.rows))} tools, prompts and resources,
      the ones that fail most first.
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

  defp asked(%{path: path} = assigns) when path in [nil, false],
    do: ~H"Asked the client a question"

  defp asked(assigns), do: ~H|<.link patch={@path}>Asked the client a question</.link>|

  defp value(%{text: nil} = assigns), do: ~H|<span class="mute">–</span>|
  defp value(assigns), do: ~H"{@text}"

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
                <th>Time, UTC</th>
                <th>Failed by</th>
                <th>Call</th>
                <th>What happened</th>
                <th :if={@all_nodes?}>Node</th>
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
                  >{time(failure.at, @calls.read_at)}</button>
                </td>
                <td>{kinds()[failure.outcome]}</td>
                <td class="wrap"><code>{failure.name || failure.method}</code></td>
                <td class="wrap"><.what_happened failure={failure} /></td>
                <td :if={@all_nodes?}><code>{failure.node}</code></td>
              </tr>
              <tr :if={failure.id in @opened} class="more" id={"#{@id}-failure-#{failure.id}"}>
                <td colspan={if @all_nodes?, do: 5, else: 4}><.failure failure={failure} /></td>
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
        <dd :if={@failure.session}>{session(@failure.session)}</dd>
        <dt :if={@failure.trace_id}>Trace</dt>
        <dd :if={@failure.trace_id}>
          <code>{@failure.trace_id}</code> {trace_origin(@failure.trace_origin)}
        </dd>
      </dl>
      <%= if @failure.request do %>
        <h3>
          Request{if @failure.request_size, do: ", #{count(@failure.request_size, "byte", "bytes")}"}
        </h3>
        <pre><%= for part <- Regex.split(~r/\*\*redacted\*\*/, @failure.request, include_captures: true) do %><mark :if={part == masked()}>{part}</mark>{if part != masked(), do: part}<% end %></pre>
        <p :if={@failure.method == "resources/read"} class="fine">
          This is the resource's template. The values in its URI are never stored, since
          <code>redact: true</code> can't mark part of a URI.
        </p>
      <% end %>
      <%= if @failure.stacktrace != [] do %>
        <h3>Exception</h3>
        <pre>{Enum.join(["** (#{@failure.error_class})" | @failure.stacktrace], "\n  ")}</pre>
        <p class="fine">
          An exception's text is never stored, since it can quote what the client sent.
        </p>
      <% end %>
    </div>
    """
  end

  ## How far back it goes

  defp histories?(%{histories: histories} = calls) do
    recording = histories |> Enum.map(&(&1.recording_since != nil)) |> Enum.uniq()
    entries?(calls) or length(recording) > 1
  end

  # Such as A2A requests, which can push every call out of a full history.
  defp entries?(%{histories: histories}), do: Enum.any?(histories, & &1.oldest_at)

  defp histories(assigns) do
    ~H"""
    <ul id={"#{@id}-history"} class="fine">
      <li :for={history <- @calls.histories}>
        History on <code>{history.node}</code> {how_far(history, @calls.read_at)}
      </li>
    </ul>
    """
  end

  defp how_far(%{oldest_at: nil, recording_since: nil}, _read_at), do: "isn't recorded."
  defp how_far(%{oldest_at: nil}, _read_at), do: "is empty."

  defp how_far(%{oldest_at: at, recording_since: nil}, read_at),
    do: "goes back to #{time(at, read_at)}, and isn't recorded now."

  defp how_far(%{oldest_at: at, full: true}, read_at),
    do: "goes back to #{time(at, read_at)}. It's full, so each new entry drops the oldest."

  defp how_far(%{oldest_at: at}, read_at), do: "goes back to #{time(at, read_at)}."

  ## In words

  defp kinds, do: @kinds
  defp high_error_rate, do: @high_error_rate
  defp masked, do: @masked

  defp failed_by(0), do: nil
  defp failed_by(calls), do: format_number(calls)

  defp none_failed(1), do: "The only call didn't fail."
  defp none_failed(total), do: "None of the #{format_number(total)} calls failed."

  defp in_short(%{outcome: :exception, error_class: class}) when is_binary(class),
    do: class |> String.split(".") |> List.last()

  defp in_short(%{outcome: :exception}), do: "Exception"
  defp in_short(%{outcome: :tool_error}), do: "Tool error"
  defp in_short(%{error_code: nil}), do: "Protocol error"
  defp in_short(%{error_code: code}), do: String.trim("#{code} #{@error_names[code]}")

  defp session(:none), do: "None: this client doesn't keep one"
  defp session(end_of_id), do: "…#{end_of_id}"

  defp trace_origin(:client), do: "sent by the client"
  defp trace_origin(:opentelemetry), do: "from OpenTelemetry"

  defp trace_origin(:generated),
    do: "made by Phantom, so your tracing tool doesn't know it"

  defp trace_origin(_unknown), do: nil

  defp time(microseconds, read_at),
    do: microseconds |> DateTime.from_unix!(:microsecond) |> format_time(read_at)

  defp percent(nil), do: nil

  defp percent(rate) do
    case Float.round(rate * 100, 1) do
      +0.0 when rate > 0 -> "<0.1%"
      percent when percent == trunc(percent) -> "#{trunc(percent)}%"
      percent -> "#{percent}%"
    end
  end
end
