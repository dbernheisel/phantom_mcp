defmodule Phantom.Dashboard.Trace do
  @moduledoc """
  The dashboard's Trace page: the calls to a module's functions, who sends
  messages to a process, or what a process starts, links to and how it exits.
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

  alias Phantom.Dashboard.Tracing

  # As the runtime names them.
  @modes [
    {"calls", "Calls to a module"},
    {"messages_to", "Messages sent to a process"},
    {"exits", "What a process starts, links to and how it exits"}
  ]

  @impl true
  def update(assigns, socket), do: {:ok, Tracing.update(assigns, socket, opens_with(assigns))}

  # What it opens with. Its button still starts it.
  defp opens_with(%{process: "" <> process}), do: %{"mode" => "messages_to", "target" => process}
  defp opens_with(_assigns), do: %{"mode" => "calls", "target" => ""}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Tracing.handle_event(event, params, socket, &prepare/1)}

  defp prepare(%{"mode" => "calls", "target" => ""}), do: {:error, "Name a module."}
  defp prepare(%{"target" => ""}), do: {:error, "Name a process, or give its pid."}

  defp prepare(%{"mode" => "calls", "target" => module}),
    do: {:ok, :trace, %{"mode" => "calls", "module" => module}}

  defp prepare(%{"mode" => mode, "target" => process}) when mode in ["messages_to", "exits"],
    do: {:ok, :trace, %{"mode" => mode, "process" => process}}

  defp prepare(_form), do: {:error, "Pick what to trace."}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :modes, @modes)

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
          form={@form}
          label={if @form["mode"] == "calls", do: "Module", else: "Process"}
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
        </Tracing.trace_form>
        <Tracing.outcome :let={trace} trace={@trace} problem={@problem} selected={@selected}>
          <.traced
            :if={trace.results != []}
            trace={trace}
            mode={trace.form["mode"]}
            rows={rows(trace)}
          />
        </Tracing.outcome>
        <p class="mute">
          Refresh checks whether a trace is running. Only the button starts one, and a node runs
          one at a time.
        </p>
      </.page>
    </div>
    """
  end

  defp traced(assigns) do
    assigns = assign(assigns, :columns, columns(assigns.mode))

    ~H"""
    <h2>{heading(@mode, @trace.form["target"])} <span>{Tracing.span(@trace)}</span></h2>
    <p :if={@rows == []}>Nothing happened in that time.</p>
    <div :if={@rows != []} class="scroll">
      <table>
        <thead>
          <tr>
            <th :for={{title, class, _cell} <- @columns} class={class}>{title}</th>
            <th :if={@trace.selected == "all"}>Node</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td :for={{_title, class, cell} <- @columns} class={class || "wrap"}>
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

  defp heading("calls", module), do: "Calls to #{module}"
  defp heading("messages_to", process), do: "Messages sent to #{process}"
  defp heading("exits", process), do: "What #{process} starts, links to and how it exits"

  defp columns("calls") do
    [
      {"Function", nil, & &1.function},
      {"Calls", "num", &format_number(&1.calls)},
      {"Time", "num", &format_microseconds(&1.time_us)}
    ]
  end

  defp columns("messages_to") do
    [
      {"Sender", nil, & &1.sender},
      {"Message", nil, & &1.kind},
      {"Count", "num", &format_number(&1.count)}
    ]
  end

  defp columns("exits") do
    [
      {"Event", nil, & &1.event},
      {"With", nil, &(&1.other || "–")},
      {"Detail", nil, &(&1.detail || "–")}
    ]
  end

  # What a process does stays in its order, node by node.
  defp rows(%{form: %{"mode" => mode}, results: results}) do
    rows = Enum.flat_map(results, & &1.rows)

    case mode do
      "calls" -> Enum.sort_by(rows, & &1.time_us, :desc)
      "messages_to" -> Enum.sort_by(rows, & &1.count, :desc)
      "exits" -> rows
    end
  end
end
