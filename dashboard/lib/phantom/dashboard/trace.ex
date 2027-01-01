defmodule Phantom.Dashboard.Trace do
  @moduledoc """
  The dashboard's Trace page: the calls to a module's functions, how long each
  call takes, who sends messages to a process, or what a process starts, links
  to and how it exits. How long calls take is by function, in the order of the
  calls, or as a flame graph.
  It traces only when its button is picked, for 5 seconds, one trace at a time
  on a node. It never shows a message or an argument.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Trace} id="trace" />

  Give it `runtime_opts` to trace with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_window_ms: 1_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.CallTree
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.Tracing

  # As the runtime names them.
  @modes [
    {"calls", "Calls to a module"},
    {"durations", "How long a module's calls take"},
    {"messages_to", "Messages sent to a process"},
    {"exits", "What a process starts, links to and how it exits"}
  ]
  @module_modes ["calls", "durations"]

  # Of how long a module's calls take, all from one trace.
  @views [{"functions", "Functions"}, {"sequence", "Call sequence"}, {"flame", "Flame graph"}]

  @doc false
  defdelegate how_to_add, to: Tracing

  @impl true
  def mount(socket), do: {:ok, assign(socket, sort: nil, view: "functions")}

  @impl true
  def update(assigns, socket) do
    form = %{"mode" => "calls", "target" => "", "process" => ""}
    {:ok, Tracing.update(assigns, socket, form)}
  end

  @impl true
  def handle_event("sort", %{"by" => "" <> by}, socket) do
    %{sort: sort, form: %{"mode" => mode}, trace: trace} = socket.assigns
    mode = if trace.ok?, do: trace.result.form["mode"], else: mode
    {:noreply, assign(socket, sort: mode |> sort_now(sort, true) |> toggle_sort(by))}
  end

  def handle_event("show", %{"view" => view}, socket) when view in ~w[functions sequence flame],
    do: {:noreply, assign(socket, view: view)}

  def handle_event(event, params, socket),
    do: {:noreply, Tracing.handle_event(event, params, socket, &prepare/1)}

  defp prepare(%{"mode" => mode, "target" => ""}) when mode in @module_modes,
    do: {:error, "Name a module."}

  defp prepare(%{"target" => ""}), do: {:error, "Name a process, or give its pid."}

  defp prepare(%{"mode" => "calls", "target" => module}),
    do: {:ok, :trace, %{"mode" => "calls", "module" => module}}

  defp prepare(%{"mode" => "durations", "target" => module, "process" => ""}),
    do: {:ok, :trace, %{"mode" => "durations", "module" => module}}

  defp prepare(%{"mode" => "durations", "target" => module, "process" => process}),
    do: {:ok, :trace, %{"mode" => "durations", "module" => module, "process" => process}}

  defp prepare(%{"mode" => mode, "target" => process}) when mode in ["messages_to", "exits"],
    do: {:ok, :trace, %{"mode" => mode, "process" => process}}

  defp prepare(_form), do: {:error, "Pick what to trace."}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, modes: @modes, module_modes: @module_modes)

    ~H"""
    <div>
      <.page
        :let={_status}
        id={@id}
        title="Trace"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@status}
        verb="checked"
      >
        <:meta :let={status}>
          <span :if={Tracing.running(status, @selected)}>
            {Tracing.running(status, @selected)}
          </span>
        </:meta>
        <Tracing.trace_form
          id={@id}
          tracing={@tracing}
          form={@form}
          label={if @form["mode"] in @module_modes, do: "Module", else: "Process"}
          trace={@trace}
          runtime_opts={@runtime_opts}
          start={&"Start #{&1} trace"}
          busy="Tracing…"
          myself={@myself}
        >
          <label>
            Trace
            <select name="mode">
              <option :for={{mode, title} <- @modes} value={mode} selected={mode == @form["mode"]}>
                {title}
              </option>
            </select>
          </label>
          <:after_target :if={@form["mode"] == "durations"}>
            <Tracing.target_input label="Process, if only one" name="process" form={@form} />
          </:after_target>
        </Tracing.trace_form>
        <Tracing.outcome :let={trace} trace={@trace} problem={@problem} selected={@selected}>
          <.traced
            :if={trace.results != []}
            trace={trace}
            mode={trace.form["mode"]}
            rows={Enum.flat_map(trace.results, & &1.rows)}
            sort={@sort}
            view={@view}
            shown={Page.max_rows(@runtime_opts)}
            myself={@myself}
          />
        </Tracing.outcome>
        <p :if={@tracing} class="mute">
          Refresh checks whether a trace is running. Only the button starts one, and a node runs
          one at a time.
        </p>
      </.page>
    </div>
    """
  end

  defp traced(%{mode: "durations"} = assigns) do
    assigns = assign(assigns, views: @views, module: assigns.trace.form["target"])

    ~H"""
    <h2 class="title">
      {heading(@trace.form)} <span>{Tracing.span(@trace)}</span>
      <.view_picker :if={@rows != []} view={@view} views={@views} myself={@myself} />
    </h2>
    <%= if @view == "functions" or @rows == [] do %>
      <.traced_rows {assigns} />
      <p :if={@rows != []} class="mute">
        A call's time includes the calls it makes and what it waits for. A call that did not finish
        during the trace has no time.
      </p>
    <% else %>
      <%= for %{calls: [_ | _]} = result <- @trace.results do %>
        <h3 :if={@trace.selected == "all"}>{result.node}</h3>
        <CallTree.sequence_table
          :if={@view == "sequence"}
          calls={result.calls}
          module={@module}
          shown={@shown}
        />
        <CallTree.flame_graph
          :if={@view == "flame"}
          calls={result.calls}
          module={@module}
          shown={@shown}
        />
      <% end %>
    <% end %>
    """
  end

  defp traced(assigns) do
    ~H"""
    <h2>{heading(@trace.form)} <span>{Tracing.span(@trace)}</span></h2>
    <.traced_rows {assigns} />
    """
  end

  defp traced_rows(assigns) do
    %{mode: mode, rows: rows, shown: shown, trace: trace} = assigns
    all_nodes? = trace.selected == "all"
    sort = sort_now(mode, assigns.sort, all_nodes?)
    sorted = sort_rows(rows, sort, &value(&1, sort))

    assigns =
      assign(assigns,
        columns: columns(mode),
        headers: headers(mode, all_nodes?),
        sort: sort,
        sorted: Enum.take(sorted, shown)
      )

    ~H"""
    <p :if={@rows == []}>Nothing happened in that time.</p>
    <p :if={@sort == nil and match?([_, _ | _], @rows)} class="mute">
      In the order it happened{if @trace.selected == "all", do: " on each node"}.
    </p>
    <.cut_rows rows={@rows} shown={@shown} />
    <div :if={@rows != []} class="scroll">
      <table>
        <thead>
          <tr>
            <.sort_headers rows={@rows} sort={@sort} columns={@headers} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @sorted}>
            <td :for={{_by, _title, class, cell} <- @columns} class={class || "wrap"}>
              <%= if class do %>
                {cell.(row)}
              <% else %>
                <code>{cell.(row)}</code>
              <% end %>
            </td>
            <td :if={@trace.selected == "all"}>{row.node}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp heading(%{"mode" => "calls", "target" => module}), do: "Calls to #{module}"

  defp heading(%{"mode" => "durations", "target" => module, "process" => ""}),
    do: "How long calls to #{module} take"

  defp heading(%{"mode" => "durations", "target" => module, "process" => process}),
    do: "How long calls to #{module} take in #{process}"

  defp heading(%{"mode" => "messages_to", "target" => process}),
    do: "Messages sent to #{process}"

  defp heading(%{"mode" => "exits", "target" => process}),
    do: "What #{process} starts, links to and how it exits"

  defp columns("calls") do
    [
      {"function", "Function", nil, & &1.function},
      {"calls", "Calls", "num", &format_number(&1.calls)},
      {"time_us", "Time", "num", &time(&1.time_us)}
    ]
  end

  defp columns("durations") do
    [
      {"function", "Function", nil, & &1.function},
      {"calls", "Calls", "num", &format_number(&1.calls)},
      {"p50_us", "p50", "num", &time(&1.p50_us)},
      {"p95_us", "p95", "num", &time(&1.p95_us)},
      {"max_us", "Max", "num", &time(&1.max_us)},
      {"unfinished", "Not finished", "num", &format_number(&1.unfinished)}
    ]
  end

  defp columns("messages_to") do
    [
      {"sender", "Sender", nil, & &1.sender},
      {"kind", "Message", nil, & &1.kind},
      {"count", "Count", "num", &format_number(&1.count)}
    ]
  end

  defp columns("exits") do
    [
      {"event", "Event", nil, & &1.event},
      {"other", "With", nil, &(&1.other || "–")},
      {"detail", "Detail", nil, &(&1.detail || "–")}
    ]
  end

  defp time(nil), do: "–"

  defp time(us) do
    assigns = %{text: format_microseconds(us)}
    ~H"<.quantity text={@text} />"
  end

  defp headers(mode, all_nodes?) do
    columns = for {by, title, class, _cell} <- columns(mode), do: {by, title, class}
    if all_nodes?, do: columns ++ [{"node", "Node", nil}], else: columns
  end

  defp value(row, {by, _direction}), do: row[String.to_existing_atom(by)]

  # What a process does opens in its order, node by node.
  @default_sorts %{
    "calls" => {"time_us", :desc},
    "durations" => {"p95_us", :desc},
    "messages_to" => {"count", :desc}
  }

  defp sort_now(mode, sort, all_nodes?),
    do: shown_sort(sort, headers(mode, all_nodes?), @default_sorts[mode])
end
