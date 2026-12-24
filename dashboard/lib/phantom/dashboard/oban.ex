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
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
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

  defp read_all(args, opts) do
    with {:ok, result} <- read_queues(args, opts),
         do: {:ok, %{result | rows: Enum.map(result.rows, &Map.merge(@unsent, &1))}}
  end

  # The runtime lists all nodes' queues node by node, and its caps would leave
  # out a later node's longest. So each node is read apart, and `max_rows` is
  # for all of them together again.
  defp read_queues(%{"nodes" => ["all"]} = args, opts) do
    opts = Keyword.put_new(opts, :max_rows, 100)

    results =
      for {_node, result} <- Page.read_each(Page.every_node("all"), &Runtime.oban/2, args, opts) do
        {:ok, result} = Page.without_count_note({:ok, result})
        result
      end

    cut = results |> Enum.map(&longest_cut/1) |> Enum.max()

    rows =
      results
      |> Enum.flat_map(& &1.rows)
      |> Enum.filter(&(available(&1) >= cut))
      |> Enum.sort_by(&{-available(&1), &1.queue, &1.node})
      |> Enum.take(opts[:max_rows])

    {:ok,
     %{
       rows: rows,
       total: Enum.sum_by(results, & &1.total),
       notes: results |> Enum.flat_map(& &1.notes) |> Enum.uniq(),
       errors: Enum.flat_map(results, & &1.errors)
     }}
  end

  defp read_queues(args, opts), do: args |> Runtime.oban(opts) |> Page.without_count_note()

  # The most jobs that a queue the caps left out can have: as many as the last
  # one listed. Another node's shorter queues don't belong above it.
  defp longest_cut(%{rows: [_ | _] = rows, total: total}) when length(rows) < total,
    do: rows |> List.last() |> available()

  defp longest_cut(_result), do: 0

  defp available(queue), do: queue.available || 0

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
            {top(queues, "queue", "queues")}, most available jobs first
          </span>
        </:meta>
        <p :if={queues.rows == [] and not available?()}>{how_to_add()}</p>
        <div :if={queues.rows != []} class="scroll">
          <table>
            <thead>
              <tr>
                <th>Queue</th>
                <th :if={@selected == "all"}>Node</th>
                <th class="num">Available</th>
                <th class="num">Executing</th>
                <th class="num">Retryable</th>
                <th class="num">Limit used</th>
                <th class="num">Oldest wait</th>
                <%= if met?(queues) do %>
                  <th>Available, 10 min</th>
                  <th class="num">Finished/min</th>
                  <th class="num">Failed/min</th>
                  <th class="num">Run p95</th>
                  <th class="num">Wait p95</th>
                <% end %>
              </tr>
            </thead>
            <tbody>
              <tr :for={queue <- queues.rows}>
                <td class="wrap"><code>{queue.queue}</code></td>
                <td :if={@selected == "all"}>{queue.node}</td>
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
                <%= if met?(queues) do %>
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
        <p :if={queues.rows != [] and not met?(queues) and not met_available?()} class="mute">
          Add :oban_met to the deps in mix.exs to see each queue's last ten minutes: how many
          jobs finish and fail, and how long they run and wait.
        </p>
      </.page>
    </div>
    """
  end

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
    most = assigns.counts |> Enum.map(&(&1 || 0)) |> Enum.max() |> max(1)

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
