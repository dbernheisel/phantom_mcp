defmodule Phantom.Dashboard.Metrics do
  @moduledoc """
  The dashboard's Metrics page: the application's own `Telemetry.Metrics`,
  measured for 10 seconds each time it reads.

  Show it in a LiveView of your own. That LiveView decides who may see it:

      <.live_component
        module={Phantom.Dashboard.Metrics}
        id="metrics"
        runtime_opts={[metrics: MyAppWeb.Telemetry]}
      />

  `:metrics` names the module whose `metrics/0` returns the list, or is
  `{module, function}`. With `:metrics_history`, LiveDashboard's option of the
  same name, the page also sums up what the application kept. Tags are shown as
  they are, so they can hold sensitive values.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @window_ms to_timeout(second: 10)

  # Units, which the runtime returns as text, in microseconds and in bytes.
  @times %{
    "second" => 1_000_000,
    "millisecond" => 1_000,
    "microsecond" => 1,
    "nanosecond" => 0.001
  }
  @sizes %{"byte" => 1, "kilobyte" => 1_000, "megabyte" => 1_000_000}

  @doc false
  def available?(runtime_opts), do: runtime_opts[:metrics] != nil

  @doc false
  def how_to_add do
    "The Metrics page measures the application's own Telemetry.Metrics. Name the module that " <>
      "lists them in your router: runtime_opts: [metrics: MyAppWeb.Telemetry]."
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket) do
    window_ms = Page.window_ms(socket.assigns.runtime_opts, @window_ms)
    Page.read(socket, :metrics, &read_metrics/2, %{"window_ms" => window_ms})
  end

  defp read_metrics(args, opts) do
    if available?(opts) do
      with {:ok, result} <- Runtime.metrics(args, opts),
           do: {:ok, Map.put(result, :window_ms, args["window_ms"])}
    else
      {:ok, %{rows: [], total: 0, notes: [], errors: []}}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={metrics}
        id={@id}
        title="Metrics"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@metrics}
      >
        <:meta :let={metrics}>
          <%= if available?(@runtime_opts) do %>
            <span>{list_name(@runtime_opts[:metrics])}</span>
            <span>measured for {format_duration(metrics.window_ms)}</span>
          <% end %>
        </:meta>
        <p :if={not available?(@runtime_opts)}>{how_to_add()}</p>
        <.values rows={from(metrics, "window")} all_nodes={@selected == "all"} />
        <%= if from(metrics, "history") != [] do %>
          <h2>History</h2>
          <.values rows={from(metrics, "history")} all_nodes={@selected == "all"} history />
        <% end %>
        <p :if={Enum.any?(metrics.rows, &(tags(&1) != ""))} class="mute">
          Tags are shown as they are, and can hold sensitive values.
        </p>
      </.page>
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :all_nodes, :boolean, required: true
  attr :history, :boolean, default: false

  defp values(assigns) do
    ~H"""
    <div :if={@rows != []} class="scroll">
      <table>
        <thead>
          <tr>
            <th>Metric</th>
            <th>Tags</th>
            <th :if={@all_nodes}>Node</th>
            <th class="num">Events</th>
            <th class="num">Sum</th>
            <th class="num">Last</th>
            <th class="num">Mean</th>
            <th class="num">p95</th>
            <th :if={@history}>From, UTC</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="wrap"><code>{row.name}</code></td>
            <td class="wrap"><code>{tags(row)}</code></td>
            <td :if={@all_nodes}>{row.node}</td>
            <td class="num">{format_number(row.count)}</td>
            <td :for={key <- [:sum, :last, :avg, :p95]} class="num">{value(row[key], row.unit)}</td>
            <td :if={@history}>{seconds(row.first_at)} to {seconds(row.last_at)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp from(metrics, source), do: Enum.filter(metrics.rows, &(&1.source == source))

  defp list_name({module, function}), do: "#{inspect(module)}.#{function}/0"
  defp list_name(module), do: list_name({module, :metrics})

  # LiveDashboard's history has one label for all of a row's tags.
  defp tags(%{tags: tags}), do: Enum.map_join(tags, " ", fn {tag, value} -> "#{tag}=#{value}" end)
  defp tags(row), do: row[:label] || ""

  # "2025-12-23T14:26:40.000000Z", to the second.
  defp seconds(<<date::binary-size(10), "T", time::binary-size(8), _rest::binary>>),
    do: "#{date} #{time}"

  # A metric has the values of its kind only.
  defp value(nil, _unit), do: "–"

  defp value(value, unit) when is_map_key(@times, unit) and value >= 0,
    do: format_microseconds(value * @times[unit])

  defp value(value, unit) when is_map_key(@sizes, unit) and value >= 0,
    do: format_bytes(round(value * @sizes[unit]))

  defp value(value, "unit"), do: number(value)
  defp value(value, unit), do: "#{number(value)} #{unit}"

  defp number(value) when is_integer(value), do: format_number(value)
  defp number(value) when value == trunc(value), do: value |> trunc() |> format_number()
  defp number(value), do: to_string(Float.round(value, 2))
end
