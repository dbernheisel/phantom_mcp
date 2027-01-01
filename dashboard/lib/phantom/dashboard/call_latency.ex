defmodule Phantom.Dashboard.CallLatency do
  @moduledoc """
  The dashboard's Call latency page: how long one GenServer's messages wait and
  take to handle, and who's blocked on it. It measures only when its button is
  picked, for 5 seconds, with a trace of that process on its own node.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.CallLatency} id="call-latency" />

  Give it `runtime_opts` to measure with options of `Phantom.Tools.Runtime`,
  such as `runtime_opts={[max_window_ms: 1_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Dashboard.Tracing

  @messages [
    {"request", "Message", nil},
    {"count", "Count", "num"},
    {"wait_p50_us", "Wait p50", "num"},
    {"wait_p95_us", "Wait p95", "num"},
    {"handle_p50_us", "Handling p50", "num"},
    {"handle_p95_us", "Handling p95", "num"},
    {"handle_max_us", "Handling max", "num"}
  ]
  @callers [
    {"caller", "Caller", nil},
    {"calls", "Calls", "num"},
    {"blocked_total_us", "Blocked in all", "num"},
    {"blocked_max_us", "Longest", "num"}
  ]
  @default_sorts %{messages: nil, callers: {"blocked_total_us", :desc}}

  @doc false
  defdelegate how_to_add, to: Tracing

  @impl true
  def mount(socket), do: {:ok, assign(socket, sorts: @default_sorts)}

  @impl true
  def update(assigns, socket),
    do: {:ok, Tracing.update(assigns, socket, %{"target" => ""})}

  @impl true
  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[request count wait_p50_us wait_p95_us handle_p50_us handle_p95_us handle_max_us],
      do: {:noreply, Page.toggle_sort(socket, :messages, by)}

  def handle_event("sort_callers", %{"by" => by}, socket)
      when by in ~w[caller calls blocked_total_us blocked_max_us],
      do: {:noreply, Page.toggle_sort(socket, :callers, by)}

  def handle_event(event, params, socket),
    do: {:noreply, Tracing.handle_event(event, params, socket, &prepare/1)}

  defp prepare(%{"target" => ""}), do: {:error, "Name a GenServer, or give its pid."}
  defp prepare(%{"target" => process}), do: {:ok, :call_latency, %{"process" => process}}

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={_status}
        id={@id}
        title="Call latency"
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
          label="GenServer"
          trace={@trace}
          runtime_opts={@runtime_opts}
          start={&"Measure for #{&1}"}
          busy="Measuring…"
          myself={@myself}
        />
        <Tracing.outcome :let={trace} trace={@trace} problem={@problem} selected={@selected}>
          <.measured
            :for={result <- trace.results}
            trace={trace}
            summary={hd(section(result, "summary"))}
            messages={section(result, "calls") ++ section(result, "messages")}
            callers={section(result, "callers")}
            sorts={@sorts}
            shown={Page.max_rows(@runtime_opts)}
            myself={@myself}
          />
        </Tracing.outcome>
        <p :if={@tracing} class="mute">
          Refresh checks whether a trace is running. Only the button starts one.
        </p>
      </.page>
    </div>
    """
  end

  defp section(result, section), do: Enum.filter(result.rows, &(&1.section == section))

  # Nil when the process exited while it was measured.
  defp waiting(nil), do: "–"
  defp waiting(count), do: format_number(count)

  # A caller's name is there when it has one.
  defp caller(row), do: ProcessReader.label_first(row, row[:name] || row.caller)

  defp value(row, {"caller", _direction}), do: caller(row)
  defp value(row, {by, _direction}), do: row[String.to_existing_atom(by)]

  defp sorted(rows, sort, shown),
    do: rows |> sort_rows(sort, &value(&1, sort)) |> Enum.take(shown)

  defp measured(assigns) do
    assigns = assign(assigns, message_columns: @messages, caller_columns: @callers)

    ~H"""
    <section>
      <h2>
        {@trace.form["target"]}
        <span>
          {if @trace.selected == "all", do: @summary.node, else: @summary.process}, {Tracing.span(
            @trace
          )}
        </span>
      </h2>
      <dl>
        <dt>Busy</dt>
        <dd>{@summary.busy_percent}%</dd>
        <dt>Messages handled</dt>
        <dd>{format_number(@summary.handled)}</dd>
        <dt>Waiting now</dt>
        <dd class={queue_level(@summary.message_queue_len || 0)}>
          {waiting(@summary.message_queue_len)}
        </dd>
      </dl>
      <p :if={@messages == []}>It handled no messages that arrived in that time.</p>
      <%= if @messages != [] do %>
        <h2>Messages</h2>
        <p :if={@sorts.messages == nil and match?([_, _ | _], @messages)} class="mute">
          Calls first, and those that took the most time in all first.
        </p>
        <.cut_rows rows={@messages} shown={@shown} />
        <div class="scroll">
          <table aria-label="Messages">
            <thead>
              <tr>
                <.sort_headers
                  rows={@messages}
                  sort={@sorts.messages}
                  columns={@message_columns}
                  myself={@myself}
                />
              </tr>
            </thead>
            <tbody>
              <tr :for={message <- sorted(@messages, @sorts.messages, @shown)}>
                <td class="wrap"><code>{message.request}</code></td>
                <td class="num">{format_number(message.count)}</td>
                <td
                  :for={
                    key <- [
                      :wait_p50_us,
                      :wait_p95_us,
                      :handle_p50_us,
                      :handle_p95_us,
                      :handle_max_us
                    ]
                  }
                  class="num"
                >
                  <.quantity text={format_microseconds(message[key])} />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      <% end %>
      <%= if @callers != [] do %>
        <h2>Callers, and how long they were blocked</h2>
        <.cut_rows rows={@callers} shown={@shown} />
        <div class="scroll">
          <table aria-label="Callers">
            <thead>
              <tr>
                <.sort_headers
                  rows={@callers}
                  sort={@sorts.callers}
                  event="sort_callers"
                  columns={@caller_columns}
                  myself={@myself}
                />
              </tr>
            </thead>
            <tbody>
              <tr :for={caller <- sorted(@callers, @sorts.callers, @shown)}>
                <td class="wrap"><code>{caller(caller)}</code></td>
                <td class="num">{format_number(caller.calls)}</td>
                <td class="num"><.quantity text={format_microseconds(caller.blocked_total_us)} /></td>
                <td class="num"><.quantity text={format_microseconds(caller.blocked_max_us)} /></td>
              </tr>
            </tbody>
          </table>
        </div>
      <% end %>
    </section>
    """
  end
end
