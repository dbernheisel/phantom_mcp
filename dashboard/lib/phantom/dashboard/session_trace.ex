defmodule Phantom.Dashboard.SessionTrace do
  @moduledoc """
  The dashboard's Session trace page: the calls of one session, of one caller, or those with
  one trace ID, in the order they were received, on whichever node. Each has its trace and span ID, its
  masked request and how it was answered. It draws them as a diagram too.

  The calls are from `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.SessionTrace} id="session-trace" />

  To draw the diagram, give it `map_script`, as the
  [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html) shows. It
  opens on all nodes, as any of them can take a session's calls. Give it `runtime_opts` to
  wait longer or less for each, such as `runtime_opts={[timeout: 2_000]}`.

  A session's ID lets whoever has it act as that client, and LiveView logs what a form was
  sent with at the debug level. So turn that off for your LiveView, with
  `use Phoenix.LiveView, log: false`, or add `"session_or_trace_id"` to Phoenix's
  `:filter_parameters`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components
  import Phantom.Dashboard.Flowchart, only: [flowchart: 1]

  alias Phantom.Dashboard.CallDetail
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.SequenceDiagram
  alias Phantom.Dashboard.SessionTraceReader
  alias Phoenix.LiveView.JS

  @default_sort {"received_at", :asc}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       find: nil,
       sort: @default_sort,
       cursors: {@default_sort, []},
       opened: MapSet.new(),
       view: "table",
       map_script: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    another? = is_map_key(assigns, :find) and assigns.find != socket.assigns.find
    socket = if another?, do: from_the_start(socket), else: socket
    {:ok, Page.update(assigns, socket, &read/1, "all")}
  end

  defp from_the_start(%{assigns: %{sort: sort}} = socket) do
    # The ID can be a trace's, whose calls have no column for it.
    sort = if match?({"trace", _direction}, sort), do: @default_sort, else: sort
    assign(socket, sort: sort, cursors: {sort, []}, opened: MapSet.new())
  end

  # Alone in a host's LiveView. The dashboard gets this itself, to keep the ID from page to
  # page.
  @impl true
  def handle_event("find_calls", params, socket) do
    {:ok, socket} = update(%{find: sent(params, socket.assigns.find)}, socket)
    {:noreply, socket}
  end

  def handle_event("show", %{"view" => view}, socket) when view in ~w[table map],
    do: {:noreply, assign(socket, view: view)}

  def handle_event("sort", %{"by" => by}, %{assigns: assigns} = socket),
    do: {:noreply, socket |> assign(sort: toggle_sort(sort(assigns), by)) |> turn([])}

  # From the last call shown, so that a page starts where the one before ended, whatever
  # came in since. While another sort loads, the ones shown say nothing of it, so it starts over.
  def handle_event("show_next", _params, %{assigns: assigns} = socket) do
    sort = sort(assigns)

    case assigns.trace.result do
      %{cursor: cursor, sorts: %{calls: ^sort}} when cursor != nil ->
        {:noreply, turn(socket, Enum.uniq([cursor | cursors(assigns)]))}

      %{cursor: cursor} when cursor != nil ->
        {:noreply, turn(socket, [])}

      _nothing_shown ->
        {:noreply, socket}
    end
  end

  def handle_event("show_previous", _params, socket),
    do: {:noreply, turn(socket, Enum.drop(cursors(socket.assigns), 1))}

  def handle_event("toggle_call", %{"call" => id}, socket) do
    {:noreply,
     update(socket, :opened, fn opened ->
       if id in opened, do: MapSet.delete(opened, id), else: MapSet.put(opened, id)
     end)}
  end

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp turn(%{assigns: assigns} = socket, cursors),
    do: socket |> assign(cursors: {sort(assigns), cursors}, opened: MapSet.new()) |> read()

  defp sort(assigns), do: Page.sort(assigns, @default_sort)

  # Where each page before this one ended, the last first. Those of another sort say nothing
  # of this one, as when it's by node and only one is shown now.
  defp cursors(%{cursors: {sorted, cursors}} = assigns),
    do: if(sorted == sort(assigns), do: cursors, else: [])

  defp read(%{assigns: %{find: find} = assigns} = socket) do
    args = %{
      "find" => find,
      "after" => List.first(cursors(assigns)),
      "sorts" => %{calls: sort(assigns)}
    }

    Page.read(socket, :trace, &SessionTraceReader.read/2, args, keep: same?(socket.assigns))
  end

  # The calls of another ID don't stay while this one's are read.
  defp same?(%{selected: node, find: find, read: read}),
    do: match?(%{selected: ^node, find: ^find}, read)

  ## The ID that's looked for

  # What an ID is can't be told from its form: a client can choose a session's, also one that
  # looks like a trace's. So `SessionTraceReader` finds out, and until then none of it shows.

  @doc """
  What to look for once the page's form was sent, or nil. What the page shows of the ID that
  is looked for now stands for all of it. With a `scope`, that one goes first.

  Each has a `:sent` of its own, so the same ID is read again. The form is then a new one,
  which matters as LiveView leaves what's typed in a focused input, here maybe a whole ID.
  """
  def sent(%{"scope" => scope}, %{scopes: scopes} = current) do
    {first, others} = Enum.split_with(scopes, &(to_string(&1) == scope))
    Map.put(%{current | scopes: first ++ others}, :sent, make_ref())
  end

  def sent(%{"session_or_trace_id" => text}, current) when is_binary(text) do
    find =
      case String.trim(text) do
        "" -> nil
        "…" <> ending -> if ending == end_of(current), do: current, else: ending(ending)
        id -> %{id: id, scopes: scopes(id)}
      end

    find && Map.put(find, :sent, make_ref())
  end

  def sent(_params, _current), do: nil

  defp sent?(find), do: is_map_key(find || %{}, :sent)

  defp scopes(id) do
    [:session] ++
      if(trace_id?(id), do: [:trace], else: []) ++ if(byte_size(id) == 8, do: [:ending], else: [])
  end

  defp ending(""), do: nil
  defp ending(ending), do: %{id: ending, scopes: [:ending]}

  defp end_of(nil), do: nil
  defp end_of(%{id: id, scopes: [scope]}) when scope in [:ending, :trace_ending], do: id
  defp end_of(%{id: id}), do: HistoryReader.end_of_id(id)

  defp trace_id?(id), do: id =~ ~r/\A[0-9a-fA-F]{32}\z/

  @doc """
  What a link to the page has, for its address to keep: the last 8 characters of a session's
  ID, which lets whoever has all of it act as that client, or of a trace's, which can be a
  session's too.

      iex> Phantom.Dashboard.SessionTrace.linked(%{"session" => "019b4c1e-7a10-7000-8000-000018ec759d"})
      {:session, "18ec759d"}

      iex> Phantom.Dashboard.SessionTrace.linked(%{"trace" => "0af7651916cd43dd8448eb211c80319c"})
      {:trace, "1c80319c"}

      iex> Phantom.Dashboard.SessionTrace.linked(%{"session" => "s1"})
      nil
  """
  def linked(%{"trace" => id}), do: linked(:trace, id)
  def linked(%{"session" => id}), do: linked(:session, id)
  def linked(%{"caller" => id}), do: {:caller, id}
  def linked(_neither), do: nil

  defp linked(kind, id) when byte_size(id) == 8, do: {kind, id}

  defp linked(kind, id),
    do: if(ending = HistoryReader.given(HistoryReader.end_of_id(id)), do: {kind, ending})

  @doc "What to look for from what `linked/1` has."
  def find(nil), do: nil
  def find({:trace, ending}), do: %{id: ending, scopes: [:trace_ending]}
  def find({:session, ending}), do: ending(ending)
  def find({:caller, id}), do: %{id: id, scopes: [:caller]}

  # What the page shows of the ID. Only a trace's can be whole.
  defp shown(%{find: nil}), do: nil
  defp shown(%{find: %{scopes: [:caller]}}), do: nil
  defp shown(%{trace_id: "" <> id}), do: id
  defp shown(%{find: find, scope: :ending}), do: "…#{find.id}"
  defp shown(%{find: find}), do: "…#{end_of(find)}"

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={trace}
        id={@id}
        title="Session trace"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@trace}
      >
        <:meta :let={trace}>
          <span :if={trace.total > 0}>{how_many(trace)}</span>
        </:meta>
        <:controls>
          <.view_picker
            :if={@map_script}
            view={@view}
            views={[{"table", "Table"}, {"map", "Diagram"}]}
            myself={@myself}
          />
        </:controls>
        <%= cond do %>
          <% trace.histories == [] -> %>
          <% recording_off?(trace.histories) -> %>
            <.recording_off />
          <% true -> %>
            <.id_form id={@id} trace={trace} target={@picker_target} />
            <.found
              id={@id}
              trace={trace}
              view={@view}
              script={@map_script}
              opened={@opened}
              others?={length(@nodes) > 1}
              target={@picker_target}
              myself={@myself}
            />
        <% end %>
        <.histories id={@id} read={trace} />
      </.page>
    </div>
    """
  end

  defp how_many(%{calls: calls, total: total}) when calls == [] or length(calls) == total,
    do: count(total, "call", "calls")

  defp how_many(%{sorts: %{calls: {"received_at", _}}, skipped: 0} = trace),
    do: "Last #{length(trace.calls)} of #{count(trace.total, "call", "calls")}"

  # In the order they were received, as the pages go back from the latest.
  defp how_many(%{sorts: %{calls: {"received_at", _}}} = trace),
    do: from_to(left(trace) + 1, trace.total - trace.skipped, trace.total)

  defp how_many(%{calls: calls, skipped: skipped, total: total}),
    do: from_to(skipped + 1, skipped + length(calls), total)

  defp from_to(first, last, total),
    do: "Calls #{format_number(first)}–#{format_number(last)} of #{format_number(total)}"

  defp left(%{calls: calls, total: total, skipped: skipped}), do: total - skipped - length(calls)

  defp id_form(assigns) do
    ~H"""
    <form id={"#{@id}-find"} class="find" phx-submit="find_calls" phx-target={@target}>
      <label for={"#{@id}-find-id"}>Session or trace ID</label>
      <input
        id={"#{@id}-find-id"}
        type="text"
        name="session_or_trace_id"
        value={shown(@trace)}
        phx-mounted={sent?(@trace.find) && JS.focus()}
        autocomplete="off"
        autocapitalize="off"
        spellcheck="false"
      />
      <button type="submit">Show</button>
    </form>
    """
  end

  ## What was found

  defp found(%{trace: %{find: nil}} = assigns) do
    ~H"""
    <p>Enter a trace ID, a session ID or a session ID's last 8 characters.</p>
    """
  end

  defp found(%{trace: %{scope: nil, find: %{scopes: [:caller]}}} = assigns) do
    ~H"""
    <p>No calls from this caller{on_nodes_read(@trace)}.</p>
    <p class="fine">The history may have dropped them.</p>
    """
  end

  defp found(%{trace: %{scope: nil}} = assigns) do
    ~H"""
    <p>No calls with this ID{on_nodes_read(@trace)}.</p>
    <p class="fine">The ID may be wrong, or the history has dropped its calls.</p>
    """
  end

  defp found(%{trace: trace} = assigns) do
    assigns =
      assign(assigns,
        # With one trace, each row would say the same.
        traces?: trace.scope not in [:trace, :trace_ending],
        all_nodes?: trace.picked == "all",
        by_time?: match?({"received_at", _direction}, trace.sorts.calls)
      )

    ~H"""
    <.session :if={@trace.session} id={@id} trace={@trace} />
    <dl :if={@trace.caller} id={"#{@id}-session"} class="sum">
      <div>
        <dt>Caller</dt>
        <dd>{@trace.caller}</dd>
      </div>
      <div>
        <dt>Calls</dt>
        <dd>{format_number(@trace.total)}</dd>
      </div>
    </dl>
    <p :for={scope <- @trace.others}>
      <button
        type="button"
        class="link"
        phx-click="find_calls"
        phx-value-scope={scope}
        phx-target={@target}
      >
        {another(scope)}
      </button>
    </p>
    <%= cond do %>
      <% @trace.several -> %>
        <p>
          {@trace.several} {if @trace.scope == :ending, do: "sessions", else: "traces"} have an ID that ends in this. Enter a whole ID to see one of them.
        </p>
      <% @trace.calls == [] -> %>
        <p>The history has dropped these calls.</p>
      <% @view == "map" and @script != nil -> %>
        <.diagram id={@id} trace={@trace} script={@script} />
      <% true -> %>
        <.calls
          id={@id}
          trace={@trace}
          opened={@opened}
          traces?={@traces?}
          all_nodes?={@all_nodes?}
          myself={@myself}
        />
    <% end %>
    <p :if={length(@trace.calls) < @trace.total}>
      <button
        :if={left(@trace) > 0}
        type="button"
        class="link"
        phx-click="show_next"
        phx-target={@myself}
      >
        Show {if @by_time?, do: "earlier", else: "the next"} calls
      </button>
      <button
        :if={@trace.skipped > 0}
        type="button"
        class="link"
        phx-click="show_previous"
        phx-target={@myself}
      >
        Show {if @by_time?, do: "later", else: "the previous"} calls
      </button>
    </p>
    <p :if={!@all_nodes? and @others?} class="fine">
      These are only the calls that {@trace.picked} took. Pick all nodes to see any others.
    </p>
    <p :if={@trace.total > 0} id={"#{@id}-about"} class="fine">
      IDs from your client or OpenTelemetry find the same call in your tracing tool. Phantom makes a
      trace ID only when neither the client nor OpenTelemetry has one, and your tracing tool doesn't know that one.
      When a call was received is by its node's clock. The history has tool, prompt
      and resource calls, and other requests, such as <code>tools/list</code>. Each has a limit of
      its own, so it can go back further for one than for the other.
    </p>
    """
  end

  defp another(:session), do: "Show the session with this ID"
  defp another(:trace), do: "Show the trace with this ID"
  defp another(:ending), do: "Show the session whose ID ends in this"

  defp session(assigns) do
    ~H"""
    <dl id={"#{@id}-session"} class="sum">
      <div>
        <dt>Client</dt>
        <dd>{@trace.session.client || "Gave no name"}</dd>
      </div>
      <div :if={@trace.session.protocol}>
        <dt>Protocol</dt>
        <dd>{@trace.session.protocol}</dd>
      </div>
      <div :if={@trace.session.started_at}>
        <dt>Age</dt>
        <dd>{format_age(@trace.session.started_at, @trace.read_at)}</dd>
      </div>
      <div>
        <dt>Calls</dt>
        <dd>{format_number(@trace.total)}</dd>
      </div>
    </dl>
    """
  end

  ## The table

  defp calls(assigns) do
    ~H"""
    <div class="scroll">
      <table id={"#{@id}-calls"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@trace.sorts.calls}
              myself={@myself}
              columns={
                [
                  {"received_at", "Received, UTC", nil},
                  {"name", "Call", nil},
                  {"outcome", "Outcome", nil},
                  {"duration", "Took", "num"}
                ] ++
                  if(@all_nodes?, do: [{"node", "Node", "after-num"}], else: []) ++
                  if(@traces?, do: [{"trace", "Trace", !@all_nodes? && "after-num"}], else: []) ++
                  [{"span", "Span", (!@all_nodes? and !@traces?) && "after-num"}]
              }
            />
          </tr>
        </thead>
        <tbody :for={call <- @trace.calls}>
          <tr class={call.id in @opened && "open"}>
            <td>
              <button
                type="button"
                class="row"
                aria-expanded={to_string(call.id in @opened)}
                aria-controls={"#{@id}-call-#{call.id}"}
                phx-click="toggle_call"
                phx-value-call={call.id}
                phx-target={@myself}
              >{format_ms(call.received_at, @trace.read_at)}</button>
            </td>
            <td class="wrap">
              <code>{call.name || call.method}</code>
              <small :if={call.name}>{call.method}</small>
            </td>
            <td class={failed?(call) && "hot"}><.value text={CallDetail.outcome(call)} /></td>
            <td class="num">
              <.quantity text={call.duration_us && format_microseconds(call.duration_us)} />
            </td>
            <td :if={@all_nodes?} class="after-num"><code>{call.node}</code></td>
            <td :if={@traces?} class={!@all_nodes? && "after-num"}>
              <.start_of id={call.trace_id} />
              <small :if={call.trace_origin == :generated}>by Phantom</small>
            </td>
            <td class={(!@all_nodes? and !@traces?) && "after-num"}>
              <.start_of id={call.span_id} />
            </td>
          </tr>
          <tr :if={call.id in @opened} class="more" id={"#{@id}-call-#{call.id}"}>
            <td colspan={5 + Enum.count([@all_nodes?, @traces?], & &1)}><.call call={call} /></td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp start_of(%{id: nil} = assigns), do: ~H"<.value text={nil} />"
  defp start_of(assigns), do: ~H"<code>{start_of_id(@id)}</code>"

  # Of one that's a session's too there's only its end.
  defp start_of_id("…" <> _ending = id), do: id
  defp start_of_id(id), do: String.slice(id, 0, 8)

  defp call(assigns) do
    ~H"""
    <div class="detail">
      <dl class="facts">
        <dt :if={@call.trace_id}>Trace</dt>
        <dd :if={@call.trace_id}>
          <code>{@call.trace_id}</code> {CallDetail.trace_origin(@call.trace_origin)}
        </dd>
        <dt>Client's span</dt>
        <dd :if={@call.parent_span_id}><code>{@call.parent_span_id}</code></dd>
        <dd :if={!@call.parent_span_id}>The client sent none</dd>
        <dt :if={@call.span_id}>This call's span</dt>
        <dd :if={@call.span_id}><code>{@call.span_id}</code></dd>
      </dl>
      <div class="halves">
        <div>
          <CallDetail.request :if={@call.request} call={@call} />
          <h3 :if={!@call.request}>Request</h3>
          <p :if={!@call.request}>The params of <code>{@call.method}</code> aren't stored.</p>
        </div>
        <div>
          <h3>Response</h3>
          <p>{response(@call)}</p>
          <CallDetail.error_message call={@call} />
        </div>
      </div>
      <CallDetail.exception call={@call} />
    </div>
    """
  end

  ## The diagram

  # In the order they were received, however the table has them.
  defp diagram(%{trace: %{calls: calls} = trace} = assigns) do
    calls = Enum.sort_by(calls, fn %{position: {_value, received}} -> received end)
    caller = (trace.session && trace.session.client) || same_client(calls) || "Client"

    assigns =
      assign(assigns,
        source: SequenceDiagram.source(caller, Enum.map(calls, &drawn_call/1)),
        label: label(calls)
      )

    ~H"""
    <.flowchart id={"#{@id}-diagram"} source={@source} label={@label} script={@script} />
    <p class="fine">Red with a cross: the call failed.</p>
    """
  end

  defp same_client(calls) do
    case calls |> Enum.map(& &1.client) |> Enum.uniq() do
      [client] -> client
      _several -> nil
    end
  end

  defp drawn_call(call) do
    took = call.duration_us && format_microseconds(call.duration_us)

    %{
      node: call.node,
      request: Enum.join(Enum.reject([call.method, call.name], &is_nil/1), " "),
      answer: Enum.join(Enum.reject([in_words(call), took], &is_nil/1), ", "),
      failed?: failed?(call),
      note: call.trace_id && trace_note(call)
    }
  end

  defp trace_note(%{trace_id: id, trace_origin: :generated}),
    do: "Trace #{start_of_id(id)}, made by Phantom"

  defp trace_note(%{trace_id: id}), do: "Trace #{start_of_id(id)}"

  defp in_words(call) do
    if failed?(call),
      do: CallDetail.in_short(call),
      else: CallDetail.outcome(call) || "Not recorded"
  end

  defp label(calls) do
    all = if length(calls) == 1, do: "One call.", else: "The #{length(calls)} calls in order."

    case for(
           call <- calls,
           failed?(call),
           do: "#{call.name || call.method} with #{in_words(call)}"
         ) do
      [] -> "#{all} None failed."
      failed -> "#{all} #{length(failed)} failed: #{Enum.join(failed, ", ")}."
    end
  end

  ## In words

  defp failed?(call), do: call.outcome in HistoryReader.failures()

  defp response(%{outcome: nil}), do: "It wasn't recorded."
  defp response(%{outcome: :cancelled}), do: "None: the call was cancelled."
  defp response(%{outcome: :exception, error_code: nil}), do: "None was recorded."

  defp response(%{outcome: :exception, error_code: code}),
    do: "The client got #{CallDetail.error_name(code)}."

  defp response(%{outcome: :tool_error} = call),
    do: "The tool answered with an error#{size(call)}."

  defp response(%{outcome: :input_required} = call),
    do: "It asked the client a question#{size(call)}. The client answers in a later call."

  defp response(%{outcome: :jsonrpc_error, error_code: nil} = call),
    do: "JSON-RPC error#{size(call)}."

  defp response(%{outcome: :jsonrpc_error, error_code: code} = call),
    do: "JSON-RPC error #{CallDetail.error_name(code)}#{size(call)}."

  defp response(call), do: "#{CallDetail.outcome(call)}#{size(call)}."

  defp size(%{response_size: nil}), do: nil
  defp size(%{response_size: bytes}) when bytes < 1024, do: ", #{count(bytes, "byte", "bytes")}"
  defp size(%{response_size: bytes}), do: ", #{format_bytes(bytes)}"

  # Calls of a session can be milliseconds apart.
  defp format_ms(microseconds, read_at) do
    ms = microseconds |> div(1_000) |> rem(1_000) |> to_string() |> String.pad_leading(3, "0")
    "#{format_unix(microseconds, read_at)}.#{ms}"
  end
end
