defmodule Phantom.Dashboard.Oban do
  @moduledoc """
  The dashboard's Oban page: each queue with how many of its jobs are
  available, executing and retryable. It never shows a job's args.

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

  defp read(socket), do: Page.read(socket, :queues, &read_queues/2, %{"show" => "queues"})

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
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end

  # A queue with a producer is listed even when its jobs couldn't be counted.
  defp jobs(nil), do: "not read"
  defp jobs(count), do: format_number(count)
end
