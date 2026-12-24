defmodule Phantom.Dashboard.Telemetry do
  @moduledoc """
  The dashboard's Telemetry page: how often requests, LiveView callbacks,
  channel messages, queries, jobs and HTTP calls ran, how many failed and how
  long they took. It listens for 5 seconds each time it reads.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Telemetry} id="telemetry" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_window_ms: 2_000]}` to listen for less.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @window_ms to_timeout(second: 5)

  @kinds %{
    "requests" => "Request",
    "live_view" => "LiveView",
    "channels" => "Channel",
    "ecto" => "Query",
    "oban" => "Job",
    "http" => "HTTP call"
  }

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket) do
    window_ms = Page.window_ms(socket.assigns.runtime_opts, @window_ms)
    Page.read(socket, :timings, &read_timings/2, %{"window_ms" => window_ms})
  end

  defp read_timings(args, opts) do
    with {:ok, result} <- args |> Runtime.telemetry(opts) |> Page.without_count_note(),
         do: {:ok, Map.put(result, :window_ms, args["window_ms"])}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={timings}
        id={@id}
        title="Telemetry"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@timings}
      >
        <:meta :let={timings}>
          <span :if={timings.rows != []}>{top(timings, "name", "names")}, slowest p95 first</span>
          <span>listened for {format_duration(timings.window_ms)}</span>
        </:meta>
        <p :if={timings.rows == [] and timings.errors == []}>Nothing finished while it listened.</p>
        <div :if={timings.rows != []} class="scroll">
          <table>
            <thead>
              <tr>
                <th>Event</th>
                <th>Kind</th>
                <th :if={@selected == "all"}>Node</th>
                <th class="num">Count</th>
                <th class="num">Failed</th>
                <th class="num">p50</th>
                <th class="num">p95</th>
                <th class="num">Max</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- timings.rows}>
                <td class="wrap"><code>{row.name}</code></td>
                <td>{kind(row.section)}</td>
                <td :if={@selected == "all"}>{row.node}</td>
                <td class="num">{format_number(row.count)}</td>
                <td class="num">
                  <span class={row.errors > 0 && "warn"}>{format_number(row.errors)}</span>
                </td>
                <td class="num">{format_microseconds(row.p50_us)}</td>
                <td class="num">{format_microseconds(row.p95_us)}</td>
                <td class="num">{format_microseconds(row.max_us)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end

  # Another version's node can have kinds of its own.
  defp kind(section), do: Map.get(@kinds, section, section)
end
