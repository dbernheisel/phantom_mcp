defmodule Phantom.Dashboard.SessionTrace do
  @moduledoc """
  The dashboard's Session trace page: the calls of one session, or those with one trace ID,
  in the order they were received, on whichever node. Each has its trace and span ID, its
  masked request and how it was answered. It draws them as a diagram too.

  The calls are from `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`. Whether the session's stream is open is what Phantom knows now.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.SessionTrace} id="session-trace" />

  To draw the diagram, give it `map_script`, as the
  [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html) shows. It
  opens on all nodes, as any of them can take a session's calls. Give it `runtime_opts` to
  wait longer or less for each, such as `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components
  import Phantom.Dashboard.Flowchart, only: [flowchart: 1]

  alias Phantom.Dashboard.CallDetail
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.SequenceDiagram
  alias Phantom.Dashboard.SessionTraceReader

  @shown_first 20
  @shown_more 20
  @drawn 50

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       find: nil,
       limit: @shown_first,
       opened: MapSet.new(),
       view: "table",
       map_script: nil,
       sessions_path: nil,
       base_path: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    another? = is_map_key(assigns, :find) and assigns.find != socket.assigns.find
    socket = if another?, do: from_the_start(socket), else: socket
    {:ok, Page.update(assigns, socket, &read/1, "all")}
  end

  defp from_the_start(socket), do: assign(socket, limit: @shown_first, opened: MapSet.new())

  # Alone in a host's LiveView. The dashboard gets this itself, to keep the ID in its
  # address.
  @impl true
  def handle_event("find_calls", params, socket) do
    {:ok, socket} = update(%{find: sent(params, socket.assigns.find)}, socket)
    {:noreply, socket}
  end

  def handle_event("show", %{"view" => view}, socket) when view in ~w[table map],
    do: {:noreply, assign(socket, view: view)}

  def handle_event("show_more", _params, socket),
    do: {:noreply, socket |> update(:limit, &(&1 + @shown_more)) |> read()}

  def handle_event("toggle_call", %{"call" => id}, socket) do
    {:noreply,
     update(socket, :opened, fn opened ->
       if id in opened, do: MapSet.delete(opened, id), else: MapSet.put(opened, id)
     end)}
  end

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{find: find, limit: limit}} = socket) do
    args = %{"find" => find, "limit" => limit}
    Page.read(socket, :trace, &SessionTraceReader.read/2, args, keep: same?(socket, find))
  end

  # The calls of another ID don't stay while this one's are read.
  defp same?(%{assigns: %{selected: node, read: read}}, find), do: match?({^node, _, ^find}, read)

  ## The ID that's looked for

  @doc """
  The ID that the page's form was sent with, or nil without one. The end of the one that's
  looked for now, as the page shows it, stands for all of it.
  """
  def sent(%{"find" => text}, current) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> nil
      text == shown(current) -> current
      true -> text |> String.trim_leading("…") |> HistoryReader.given()
    end
  end

  def sent(_params, _current), do: nil

  @doc """
  What the page's address may have of an ID, or nil: a trace's, or the last 8 characters of
  a session's. Whoever has a whole one of those can use it.

      iex> Phantom.Dashboard.SessionTrace.address("0af7651916cd43dd8448eb211c80319c")
      "0af7651916cd43dd8448eb211c80319c"

      iex> Phantom.Dashboard.SessionTrace.address("019b4c1e-7a10-7000-8000-000018ec759d")
      "18ec759d"

  One that a client made up can be as short as those characters:

      iex> Enum.map(["18ec759d", "short-id", "s1", nil], &Phantom.Dashboard.SessionTrace.address/1)
      ["18ec759d", nil, nil, nil]
  """
  def address(nil), do: nil

  def address(find) do
    cond do
      trace_id?(find) -> String.downcase(find)
      find =~ ~r/\A[0-9a-f]{8}\z/ -> find
      true -> find |> HistoryReader.end_of_id() |> HistoryReader.given()
    end
  end

  defp shown(nil), do: nil

  defp shown(find) do
    if trace_id?(find), do: String.downcase(find), else: "…#{address(find)}"
  end

  defp trace_id?(find), do: find =~ ~r/\A[0-9a-fA-F]{32}\z/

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
        <:meta :let={trace}><span :if={trace.total > 0}>{how_many(trace)}</span></:meta>
        <:controls>
          <.view_picker :if={@map_script} view={@view} map="Diagram" myself={@myself} />
        </:controls>
        <%= cond do %>
          <% trace.histories == [] -> %>
          <% recording_off?(trace.histories) -> %>
            <.recording_off />
          <% true -> %>
            <.find id={@id} find={trace.find} target={@picker_target} />
            <.found
              id={@id}
              trace={trace}
              view={@view}
              script={@map_script}
              opened={@opened}
              sessions_path={@sessions_path}
              base_path={@base_path}
              others?={length(@nodes) > 1}
              myself={@myself}
            />
        <% end %>
        <.histories id={@id} read={trace} />
      </.page>
    </div>
    """
  end

  defp how_many(%{calls: calls, total: total}) when length(calls) < total,
    do: "Last #{length(calls)} of #{count(total, "call", "calls")}"

  defp how_many(%{total: total}), do: count(total, "call", "calls")

  defp find(assigns) do
    ~H"""
    <form id={"#{@id}-find"} class="find" phx-submit="find_calls" phx-target={@target}>
      <label for={"#{@id}-find-id"}>Session or trace ID</label>
      <input
        id={"#{@id}-find-id"}
        type="text"
        name="find"
        value={shown(@find)}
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
    <p>
      Enter a trace ID, a session ID or a session ID's last 8 characters, or pick a session under
      <.sessions path={@sessions_path} />.
    </p>
    """
  end

  defp found(%{trace: %{total: 0, session: nil}} = assigns) do
    ~H"""
    <p>No calls with this ID{on_nodes_read(@trace)}.</p>
    <p class="fine">The ID may be wrong, or the history has dropped its calls.</p>
    """
  end

  defp found(%{trace: trace} = assigns) do
    assigns =
      assign(assigns,
        # With one trace, each row would say the same.
        traces?: trace.sessions > 0,
        all_nodes?: trace.picked == "all"
      )

    ~H"""
    <.session :if={@trace.session} id={@id} trace={@trace} />
    <p :if={@trace.sessions > 1}>
      {@trace.sessions} sessions have an ID that ends in this. Enter a whole ID to see one of them.
    </p>
    <%= cond do %>
      <% @trace.total == 0 -> %>
        <p>
          The history has no calls of this session{on_nodes_read(@trace)}. A call shows here after it finishes.
        </p>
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
      <button type="button" class="link" phx-click="show_more" phx-target={@myself}>
        Show earlier calls
      </button>
    </p>
    <.live_trace session={@trace.session} base_path={@base_path} />
    <p :if={!@all_nodes? and @others?} class="fine">
      These are only the calls that {@trace.picked} took. Pick all nodes to see any others.
    </p>
    <p :if={@trace.total > 0} id={"#{@id}-about"} class="fine">
      IDs from your client or OpenTelemetry find the same call in your tracing tool. Phantom makes a
      trace ID only when neither the client nor OpenTelemetry has one, and your tracing tool doesn't know that one.
      Calls are in the order they were received, by each node's clock. The history has tool, prompt
      and resource calls, and other requests, such as <code>tools/list</code>. Each has a limit of
      its own, so it can go back further for one than for the other.
    </p>
    """
  end

  defp sessions(%{path: nil} = assigns), do: ~H"Sessions"
  defp sessions(assigns), do: ~H"<.link patch={@path}>Sessions</.link>"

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
      <div>
        <dt>Stream</dt>
        <dd>
          <%= if @trace.session.stream do %>
            Open on <code>{@trace.session.stream.node}</code>
          <% else %>
            None
          <% end %>
        </dd>
      </div>
    </dl>
    """
  end

  # Only the one that has the session's stream is its own.
  defp live_trace(%{session: %{stream: %{}}, base_path: "" <> _} = assigns) do
    ~H"""
    <p class="fine">
      <.link patch={
        page_path(@base_path, %{path: "trace"}, @session.stream.node, @session.stream.process)
      }>Watch this session's process live</.link>
      opens Trace, which counts the messages that reach it for a few seconds, by kind and without their contents.
    </p>
    """
  end

  defp live_trace(assigns), do: ~H""

  ## The table

  defp calls(assigns) do
    ~H"""
    <div class="scroll">
      <table id={"#{@id}-calls"}>
        <thead>
          <tr>
            <th>Received, UTC</th>
            <th>Call</th>
            <th>Outcome</th>
            <th class="num">Took</th>
            <th :if={@all_nodes?} class="after-num">Node</th>
            <th :if={@traces?} class={!@all_nodes? && "after-num"}>Trace</th>
            <th class={(!@all_nodes? and !@traces?) && "after-num"}>Span</th>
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
            <td class={failed?(call) && "hot"}><.value text={outcome(call)} /></td>
            <td class="num">
              <.value text={call.duration_us && format_microseconds(call.duration_us)} />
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
  defp start_of(assigns), do: ~H"<code>{String.slice(@id, 0, 8)}</code>"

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
        </div>
      </div>
      <CallDetail.exception call={@call} />
    </div>
    """
  end

  ## The diagram

  defp diagram(%{trace: %{calls: calls} = trace} = assigns) do
    drawn = Enum.take(calls, -@drawn)
    caller = (trace.session && trace.session.client) || same_client(calls) || "Client"

    assigns =
      assign(assigns,
        drawn: length(drawn),
        source: SequenceDiagram.source(caller, Enum.map(drawn, &drawn_call/1)),
        label: label(drawn)
      )

    ~H"""
    <p :if={@drawn < length(@trace.calls)} class="fine">
      The diagram has the latest {@drawn} of these {length(@trace.calls)} calls. The table has them all.
    </p>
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
    do: "Trace #{String.slice(id, 0, 8)}, made by Phantom"

  defp trace_note(%{trace_id: id}), do: "Trace #{String.slice(id, 0, 8)}"

  defp in_words(call) do
    if failed?(call), do: CallDetail.in_short(call), else: outcome(call) || "Not recorded"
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

  defp outcome(%{outcome: nil}), do: nil
  defp outcome(%{outcome: :exception}), do: "Exception"

  defp outcome(%{outcome: :ok, method: "tasks/get", task_status: status}) when status != nil,
    do: "OK, #{String.replace("#{status}", "_", " ")}"

  defp outcome(%{outcome: :ok, method: "tools/call", task_status: status}) when status != nil,
    do: "OK, started a task"

  defp outcome(%{outcome: :ok}), do: "OK"
  defp outcome(%{outcome: :input_required}), do: "Asked the client a question"
  defp outcome(%{outcome: :cancelled}), do: "Cancelled"
  defp outcome(call), do: CallDetail.in_short(call)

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

  defp response(call), do: "#{outcome(call)}#{size(call)}."

  defp size(%{response_size: nil}), do: nil
  defp size(%{response_size: bytes}) when bytes < 1024, do: ", #{count(bytes, "byte", "bytes")}"
  defp size(%{response_size: bytes}), do: ", #{format_bytes(bytes)}"

  # Calls of a session can be milliseconds apart.
  defp format_ms(microseconds, read_at) do
    ms = microseconds |> div(1_000) |> rem(1_000) |> to_string() |> String.pad_leading(3, "0")
    "#{format_unix(microseconds, read_at)}.#{ms}"
  end
end
