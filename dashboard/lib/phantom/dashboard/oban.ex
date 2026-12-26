defmodule Phantom.Dashboard.Oban do
  @moduledoc """
  The dashboard's Oban page: each queue with how many of its jobs are
  available, executing and retryable, how much of its limit it uses, and how
  long its oldest job has waited. With [Oban Met](https://hexdocs.pm/oban_met)
  also its last ten minutes: the jobs available, how many finished and failed,
  and how long they ran and waited. It never shows a job's args.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Oban} id="oban" />

  It reads the instance named `Oban`. Give it `runtime_opts` to read another,
  such as `runtime_opts={[oban: MyApp.Oban]}`, or with other options of
  `Phantom.Tools.Runtime`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @default_sort {"available", :desc}

  # With Oban Met only, from "trend" on.
  @columns [
    {"queue", "Queue", nil},
    {"node", "Node", nil},
    {"available", "Available", "num"},
    {"executing", "Executing", "num"},
    {"retryable", "Retryable", "num"},
    {"limit_used", "Limit used", "num"},
    {"oldest", "Oldest wait", "num"},
    {"trend", "Available, 10 min", nil},
    {"finished", "Finished/min", "num"},
    {"failed", "Failed/min", "num"},
    {"run_p95", "Run p95", "num"},
    {"wait_p95", "Wait p95", "num"}
  ]
  @column_names Enum.map(@columns, &elem(&1, 0))
  @met_columns ~w[trend finished failed run_p95 wait_p95]

  @doc false
  # Whether this node can show the page. Another node may differ.
  def available?, do: Code.ensure_loaded?(Oban)

  defp met_available?, do: Code.ensure_loaded?(Oban.Met)

  @doc false
  def how_to_add do
    "The Oban page shows queues and their jobs. This application doesn't have Oban. " <>
      "Add :oban to the deps in mix.exs."
  end

  @impl true
  def mount(socket), do: {:ok, assign(socket, sort: @default_sort)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("sort", %{"by" => by}, socket) when by in @column_names,
    do: {:noreply, assign(socket, sort: toggle_sort(socket.assigns.sort, by))}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  # What a node with an earlier phantom_mcp doesn't say about a queue.
  @unsent %{
    running: nil,
    limit: nil,
    paused_count: 0,
    finished_per_min: nil,
    failed_per_min: nil,
    run_p95_ms: nil,
    wait_p95_ms: nil
  }

  defp read(socket), do: Page.read(socket, :queues, &read_all/2, %{"show" => "queues"})

  # All nodes' queues together, and each node's in the runtime's own order.
  defp read_all(args, opts) do
    with {:ok, result} <- Page.read_whole(&Runtime.oban/2, args, opts) do
      rows =
        result.rows
        |> Enum.map(&Map.merge(@unsent, &1))
        |> Enum.sort_by(&{-(&1.available || 0), &1.queue, &1.node})

      {:ok, %{result | rows: rows}}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={queues}
        id={@id}
        title="Oban"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@queues}
      >
        <:meta :let={queues}>
          <span :if={queues.rows != []}>
            {top(
              %{queues | rows: Enum.take(queues.rows, Page.max_rows(@runtime_opts))},
              "queue",
              "queues"
            )}
          </span>
        </:meta>
        <p :if={queues.rows == [] and not available?()}>{how_to_add()}</p>
        <.queues
          :if={queues.rows != []}
          queues={queues}
          shown={Page.max_rows(@runtime_opts)}
          sort={@sort}
          node?={@selected == "all"}
          myself={@myself}
        />
        <p :if={queues.rows != [] and not met?(queues) and not met_available?()} class="mute">
          Add :oban_met to the deps in mix.exs to see each queue's last ten minutes: how many
          jobs finish and fail, and how long they run and wait.
        </p>
      </.page>
    </div>
    """
  end

  defp queues(%{queues: queues, node?: node?} = assigns) do
    met? = met?(queues)

    columns =
      for {by, _title, _class} = column <- @columns,
          node? or by != "node",
          met? or by not in @met_columns,
          do: column

    sort = shown_sort(assigns.sort, columns, @default_sort)
    rows = queues.rows |> sort_rows(sort, &value(&1, sort)) |> Enum.take(assigns.shown)
    assigns = assign(assigns, met?: met?, columns: columns, sort: sort, rows: rows)

    ~H"""
    <div class="scroll">
      <table>
        <thead>
          <tr>
            <.sort_headers rows={@queues.rows} sort={@sort} columns={@columns} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={queue <- @rows}>
            <td class="wrap"><code>{queue.queue}</code></td>
            <td :if={@node?}>{queue.node}</td>
            <td class="num">{jobs(queue.available)}</td>
            <td class="num">{jobs(queue.executing)}</td>
            <td class="num">
              <span class={queue.retryable not in [nil, 0] && "warn"}>{jobs(queue.retryable)}</span>
            </td>
            <td class="num">
              {limit_used(queue)}
              <span :if={queue.paused_count > 0} class="warn">{paused(queue)}</span>
            </td>
            <td class="num">{age(queue.oldest_available_s)}</td>
            <%= if @met? do %>
              <td><.trend counts={queue.available_by_minute} /></td>
              <td class="num">{rate(queue.finished_per_min)}</td>
              <td class="num">
                <span class={queue.failed_per_min not in [nil, 0.0] && "warn"}>
                  {rate(queue.failed_per_min)}
                </span>
              </td>
              <td class="num">{duration(queue.run_p95_ms)}</td>
              <td class="num">{duration(queue.wait_p95_ms)}</td>
            <% end %>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp value(queue, {"queue", _direction}), do: queue.queue
  defp value(queue, {"node", _direction}), do: queue.node
  defp value(queue, {"available", _direction}), do: queue.available
  defp value(queue, {"executing", _direction}), do: queue.executing
  defp value(queue, {"retryable", _direction}), do: queue.retryable
  defp value(%{limit: limit}, {"limit_used", _direction}) when limit in [nil, 0], do: nil
  defp value(queue, {"limit_used", _direction}), do: queue.running / queue.limit
  defp value(queue, {"oldest", _direction}), do: queue.oldest_available_s
  defp value(%{available_by_minute: nil}, {"trend", _direction}), do: nil
  defp value(queue, {"trend", _direction}), do: most(queue.available_by_minute)
  defp value(queue, {"finished", _direction}), do: queue.finished_per_min
  defp value(queue, {"failed", _direction}), do: queue.failed_per_min
  defp value(queue, {"run_p95", _direction}), do: queue.run_p95_ms
  defp value(queue, {"wait_p95", _direction}), do: queue.wait_p95_ms

  # In any of the last ten minutes, some of which can have no count.
  defp most(counts), do: counts |> Enum.map(&(&1 || 0)) |> Enum.max()

  # A queue with a producer is listed even when its jobs couldn't be counted.
  defp jobs(nil), do: "not read"
  defp jobs(count), do: format_number(count)

  # Whether any node's queues came from Oban Met.
  defp met?(queues), do: Enum.any?(queues.rows, & &1.available_by_minute)

  defp limit_used(%{producer_count: 0}), do: "none"

  defp limit_used(%{limit: nil, producers: producers}),
    do: if(Enum.any?(producers, & &1.responding), do: "–", else: "no answer")

  defp limit_used(queue), do: "#{format_number(queue.running)} of #{format_number(queue.limit)}"

  defp paused(%{paused_count: count, producer_count: count}), do: "paused"
  defp paused(queue), do: "#{queue.paused_count} of #{queue.producer_count} paused"

  defp rate(nil), do: "–"
  defp rate(rate) when rate < 100, do: :erlang.float_to_binary(rate, decimals: 1)
  defp rate(rate), do: rate |> round() |> format_number()

  defp age(nil), do: "–"
  defp age(seconds) when seconds < 120, do: "#{seconds} s"
  defp age(seconds) when seconds < 7_200, do: "#{div(seconds, 60)} min"
  defp age(seconds) when seconds < 172_800, do: "#{div(seconds, 3_600)} h"
  defp age(seconds), do: "#{div(seconds, 86_400)} days"

  defp duration(nil), do: "–"
  defp duration(ms), do: format_duration(ms)

  attr :counts, :list, required: true, doc: "a count for each minute, nil where there's none"

  # Each queue on a scale of its own: its shape matters here, and the title has
  # the numbers.
  defp trend(%{counts: nil} = assigns), do: ~H"–"

  defp trend(assigns) do
    most = assigns.counts |> most() |> max(1)

    bars =
      for {count, minute} <- Enum.with_index(assigns.counts), count do
        height = max(round(count / most * 16), 1)
        %{x: minute * 7, y: 16 - height, height: height}
      end

    assigns = assign(assigns, :bars, bars)

    ~H"""
    <svg class="trend" width="69" height="16" role="img">
      <title>
        {"Available in each of the last ten minutes: " <>
          Enum.map_join(@counts, ", ", &(&1 || "no count"))}
      </title>
      <rect :for={bar <- @bars} x={bar.x} y={bar.y} width="6" height={bar.height} />
    </svg>
    """
  end
end
