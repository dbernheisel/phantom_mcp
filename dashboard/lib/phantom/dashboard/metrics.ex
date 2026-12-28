defmodule Phantom.Dashboard.Metrics do
  @moduledoc """
  The dashboard's Metrics page: the application's own `Telemetry.Metrics` over
  the last 10 minutes, from a `Phantom.Tools.Runtime.MetricsBuffer` for them in
  your supervision tree. Without one, it has no figures and says how to add it.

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
  alias Phantom.Tools.Runtime.MetricsBuffer

  # Units, which the runtime returns as text, in microseconds and in bytes.
  @times %{
    "second" => 1_000_000,
    "millisecond" => 1_000,
    "microsecond" => 1,
    "nanosecond" => 0.001
  }
  @sizes %{"byte" => 1, "kilobyte" => 1_000, "megabyte" => 1_000_000}

  @columns [
    {"name", "Metric", nil},
    {"tags", "Tags", nil},
    {"node", "Node", nil},
    {"count", "Events", "num"},
    {"sum", "Sum", "num"},
    {"last", "Last", "num"},
    {"avg", "Mean", "num"},
    {"p95", "p95", "num"},
    {"first_at", "From, UTC", nil}
  ]

  @doc false
  def available?(runtime_opts), do: named?(runtime_opts) and buffered?(runtime_opts)

  defp named?(runtime_opts), do: runtime_opts[:metrics] != nil

  defp buffered?(runtime_opts) do
    runtime_opts |> Keyword.get(:metrics_buffer, MetricsBuffer) |> Process.whereis() |> is_pid()
  end

  @doc false
  def how_to_add do
    "The Metrics page shows the application's own Telemetry.Metrics. Add a buffer for them to " <>
      "your supervision tree: {Phantom.Tools.Runtime.MetricsBuffer, metrics: MyAppWeb.Telemetry}. " <>
      "Name the same module in your router: runtime_opts: [metrics: MyAppWeb.Telemetry]."
  end

  @impl true
  def mount(socket), do: {:ok, assign(socket, sorts: %{window: nil, history: nil})}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("sort", %{"by" => "" <> by}, socket),
    do: {:noreply, Page.toggle_sort(socket, :window, by)}

  def handle_event("sort_history", %{"by" => "" <> by}, socket),
    do: {:noreply, Page.toggle_sort(socket, :history, by)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :metrics, &read_metrics/2)

  defp read_metrics(args, opts) do
    if named?(opts),
      do: Page.read_whole(&Runtime.metrics/2, args, opts),
      else: {:ok, %{rows: [], total: 0, notes: [], errors: []}}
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
          <span :if={named?(@runtime_opts)}>{list_name(@runtime_opts[:metrics])}</span>
          <span :if={from(metrics, "buffer") != []}>the last 10 minutes</span>
        </:meta>
        <p :if={not named?(@runtime_opts)}>{how_to_add()}</p>
        <.values
          id={"#{@id}-window"}
          rows={Enum.reject(metrics.rows, &(&1.source == "history"))}
          all_nodes={@selected == "all"}
          sort={@sorts.window}
          event="sort"
          shown={Page.max_rows(@runtime_opts)}
          myself={@myself}
        />
        <%= if from(metrics, "history") != [] do %>
          <h2>History</h2>
          <.values
            id={"#{@id}-history"}
            rows={from(metrics, "history")}
            all_nodes={@selected == "all"}
            sort={@sorts.history}
            event="sort_history"
            shown={Page.max_rows(@runtime_opts)}
            myself={@myself}
            history
          />
        <% end %>
        <p :if={Enum.any?(metrics.rows, &(tags(&1) != ""))} class="mute">
          Tags are shown as they are, and can hold sensitive values.
        </p>
      </.page>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :all_nodes, :boolean, required: true
  attr :sort, :any, required: true
  attr :event, :string, required: true
  attr :shown, :integer, required: true
  attr :myself, :any, required: true
  attr :history, :boolean, default: false

  # The ID is around the line above the table too. LiveView moves an element with one when
  # what's before it goes, and a header in it would lose the focus.
  defp values(assigns) do
    %{all_nodes: all_nodes?, history: history?, rows: rows} = assigns
    without = [{all_nodes?, "node"}, {history?, "first_at"}]
    columns = Enum.reject(@columns, fn {by, _title, _class} -> {false, by} in without end)
    sort = shown_sort(assigns.sort, columns, nil)
    sorted = rows |> sort_rows(sort, &sort_value(&1, sort)) |> Enum.take(assigns.shown)
    assigns = assign(assigns, columns: columns, sort: sort, sorted: sorted)

    ~H"""
    <div :if={@rows != []} id={@id}>
      <p :if={@sort == nil and match?([_, _ | _], @rows)} class="mute">
        In the order your application lists them.
      </p>
      <.cut_rows rows={@rows} shown={@shown} />
      <div class="scroll">
        <table>
          <thead>
            <tr>
              <.sort_headers
                rows={@rows}
                sort={@sort}
                event={@event}
                columns={@columns}
                myself={@myself}
              />
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @sorted}>
              <td class="wrap"><code>{row.name}</code></td>
              <td class="wrap"><code>{tags(row)}</code></td>
              <td :if={@all_nodes}>{row.node}</td>
              <td class="num">{format_number(row.count)}</td>
              <td :for={key <- [:sum, :last, :avg, :p95]} class="num">
                <.quantity text={value(row[key], row.unit)} />
              </td>
              <td :if={@history}>{seconds(row.first_at)} to {seconds(row.last_at)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp from(metrics, source), do: Enum.filter(metrics.rows, &(&1.source == source))

  defp list_name({module, function}), do: "#{inspect(module)}.#{function}/0"
  defp list_name(module), do: list_name({module, :metrics})

  defp sort_value(row, {"tags", _direction}), do: tags(row)

  defp sort_value(row, {by, _direction}) when by in ~w[sum last avg p95],
    do: amount(row[String.to_existing_atom(by)], row.unit)

  defp sort_value(row, {by, _direction}), do: row[String.to_existing_atom(by)]

  # Sizes are with sizes, durations with durations, and any others with their unit's.
  defp amount(nil, _unit), do: nil
  defp amount(value, unit) when is_map_key(@sizes, unit), do: {:size, value * @sizes[unit]}
  defp amount(value, unit) when is_map_key(@times, unit), do: {:time, value * @times[unit]}
  defp amount(value, unit), do: {unit, value}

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
