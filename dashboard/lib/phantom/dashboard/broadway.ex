defmodule Phantom.Dashboard.Broadway do
  @moduledoc """
  The dashboard's Broadway page: the [Broadway](https://hexdocs.pm/broadway)
  pipelines on each node, and the stages of one, as a table or a map. Each stage
  has its options, how many processes run it and the messages waiting for them.
  With a `Phantom.Tools.Runtime.BroadwayBuffer` also its last 10 minutes: how many
  messages it handled and failed, how long they took and how busy it was. It
  never shows a message, its data or its metadata.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Broadway} id="broadway" />

  To draw the map too, give it `map_script`, as the
  [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html)
  shows. Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`,
  such as `runtime_opts={[broadway_buffer: MyApp.BroadwayBuffer]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components
  import Phantom.Dashboard.Flowchart, only: [flowchart: 1]

  alias Phantom.Dashboard.Flowchart
  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  # With a buffer only, those of @counted.
  @pipeline_columns [
    {"pipeline", "Pipeline", nil},
    {"node", "Node", nil},
    {"processes", "Processes", "num"},
    {"waiting", "Messages waiting", "num"},
    {"messages", "Messages/min", "num"},
    {"failed", "Failed/min", "num"},
    {"busiest", "Busiest stage", "after-num"}
  ]
  @stage_columns [
    {"stage", "Stage", nil},
    {"options", "Options", nil},
    {"processes", "Processes", "num"},
    {"waiting", "Messages waiting", "num"},
    {"messages", "Messages/min", "num"},
    {"failed", "Failed/min", "num"},
    {"p95", "p95 time", "num"},
    {"busy", "Busy", "num"}
  ]
  @counted ~w[messages failed busiest p95 busy]
  @pipeline_names Enum.map(@pipeline_columns, &elem(&1, 0))
  @stage_names Enum.map(@stage_columns, &elem(&1, 0))

  @doc false
  # Whether this node can show the page. Another node may differ.
  def available?, do: Code.ensure_loaded?(Broadway)

  @doc false
  def how_to_add do
    "The Broadway page shows pipelines and their stages. This application doesn't have " <>
      "Broadway. Add :broadway to the deps in mix.exs."
  end

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       sorts: %{pipelines: nil, stages: nil},
       picked: nil,
       view: "table",
       map_script: nil
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("select_pipeline", %{"pipeline" => pipeline, "node" => node}, socket),
    do: {:noreply, assign(socket, picked: {pipeline, node})}

  def handle_event("show", %{"view" => view}, socket) when view in ~w[table map],
    do: {:noreply, assign(socket, view: view)}

  def handle_event("sort", %{"by" => by}, socket) when by in @pipeline_names,
    do: {:noreply, Page.toggle_sort(socket, :pipelines, by)}

  def handle_event("sort_stages", %{"by" => by}, socket) when by in @stage_names,
    do: {:noreply, Page.toggle_sort(socket, :stages, by)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :pipelines, &read_pipelines/2)

  # The page says itself how to add a buffer when no node has one.
  defp read_pipelines(args, opts) do
    with {:ok, result} <- Page.read_whole(&Runtime.broadway/2, args, opts) do
      if counted?(result),
        do: {:ok, result},
        else:
          {:ok, %{result | notes: Enum.reject(result.notes, &(&1 =~ "to your supervision tree"))}}
    end
  end

  # Whether any node has a buffer.
  defp counted?(result), do: Enum.any?(result.rows, & &1.messages_per_min)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={result}
        id={@id}
        title="Broadway"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@pipelines}
      >
        <:meta :let={result}>
          <span :if={result.rows != []}>
            {top(
              %{result | rows: Enum.take(result.rows, Page.max_rows(@runtime_opts))},
              "pipeline",
              "pipelines"
            )}
          </span>
          <span :if={counted?(result)}>the last 10 minutes</span>
        </:meta>
        <p :if={result.rows == [] and not available?()}>{how_to_add()}</p>
        <%= if result.rows != [] do %>
          <.pipelines
            id={@id}
            rows={result.rows}
            shown={Page.max_rows(@runtime_opts)}
            picked={picked(result.rows, @picked)}
            counted?={counted?(result)}
            node?={@selected == "all"}
            sort={@sorts.pipelines}
            myself={@myself}
          />
          <.pipeline
            id={@id}
            pipeline={picked(result.rows, @picked)}
            counted?={counted?(result)}
            node?={@selected == "all"}
            view={@view}
            script={@map_script}
            sort={@sorts.stages}
            myself={@myself}
          />
        <% end %>
      </.page>
    </div>
    """
  end

  # The first is the one that fails most. On another node, it's the one of the same name.
  defp picked(rows, nil), do: hd(rows)

  defp picked(rows, {name, node}) do
    Enum.find(rows, &(&1.pipeline == name and &1.node == node)) ||
      Enum.find(rows, hd(rows), &(&1.pipeline == name))
  end

  defp pipelines(assigns) do
    %{rows: rows, counted?: counted?, node?: node?} = assigns

    columns =
      for column <- columns(@pipeline_columns, counted?),
          node? or elem(column, 0) != "node",
          do: column

    default = if counted?, do: {"failed", :desc}, else: {"waiting", :desc}
    sort = shown_sort(assigns.sort, columns, default)

    sorted =
      rows |> sort_rows(sort, &pipeline_value(&1, elem(sort, 0))) |> Enum.take(assigns.shown)

    assigns = assign(assigns, columns: columns, sort: sort, sorted: sorted)

    ~H"""
    <div class="scroll">
      <table id={"#{@id}-pipelines"}>
        <thead>
          <tr>
            <.sort_headers rows={@rows} sort={@sort} columns={@columns} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @sorted}>
            <td class="wrap">
              <button
                type="button"
                class="link"
                aria-pressed={to_string(row == @picked)}
                phx-click="select_pipeline"
                phx-value-pipeline={row.pipeline}
                phx-value-node={row.node}
                phx-target={@myself}
              >
                <code>{row.pipeline}</code>
              </button>
            </td>
            <td :if={@node?}>{row.node}</td>
            <td class="num">
              <span :if={row.error} class="bad">Didn't answer</span>
              <.value :if={!row.error} text={row.process_count && format_number(row.process_count)} />
            </td>
            <td class="num"><.waiting count={row.message_queue_len} /></td>
            <%= if @counted? do %>
              <td class="num"><.value text={rate(row.messages_per_min)} /></td>
              <td class="num"><.failed row={row} /></td>
              <td class="after-num"><.value text={busiest(row)} /></td>
            <% end %>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp pipeline(assigns) do
    ~H"""
    <h2 class="title">
      <code>{@pipeline.pipeline}</code> <span :if={@node?}>on {@pipeline.node}</span>
      <.view_picker :if={@script} view={@view} myself={@myself} />
    </h2>
    <%= if @view == "map" and @script do %>
      <.flowchart
        id={"#{@id}-map"}
        source={map(@pipeline.stages)}
        label={"The stages of #{@pipeline.pipeline} on #{@pipeline.node}, which the table lists"}
        script={@script}
      />
      <p class="mute">
        Red: 10% or more of the messages fail, or 1,000 or more wait. Orange: some fail, or 100
        or more wait.
      </p>
    <% else %>
      <.stages {assigns} />
    <% end %>
    <p :if={@counted?} class="mute">
      Failed counts a message that raised or that your code marked as failed. Busy is the share
      of the time that the stage's processes worked. Broadway does not report on producers.
    </p>
    <p :if={not @counted?} class="mute">
      To see how many messages each stage handles and fails, how long they take and how busy it
      is, add Phantom.Tools.Runtime.BroadwayBuffer to your supervision tree.
    </p>
    """
  end

  defp stages(assigns) do
    %{pipeline: %{stages: stages}, counted?: counted?} = assigns
    columns = columns(@stage_columns, counted?)
    sort = shown_sort(assigns.sort, columns, nil)
    sorted = sort_rows(stages, sort, &stage_value(&1, elem(sort, 0)))
    assigns = assign(assigns, columns: columns, sort: sort, sorted: sorted)

    ~H"""
    <p :if={@sort == nil} class="mute">In the order that messages go through them.</p>
    <div class="scroll">
      <table id={"#{@id}-stages"}>
        <thead>
          <tr>
            <.sort_headers sort={@sort} event="sort_stages" columns={@columns} myself={@myself} />
          </tr>
        </thead>
        <tbody>
          <tr :for={stage <- @sorted}>
            <td>{name(stage)}</td>
            <td class="wrap">{options(stage.options)}</td>
            <td class="num">
              <span class={stage.process_count && stage.process_count < stage.concurrency && "warn"}>
                {processes(stage)}
              </span>
            </td>
            <td class="num"><.waiting count={stage.message_queue_len} /></td>
            <%= if @counted? do %>
              <td class="num"><.value text={rate(stage.messages_per_min)} /></td>
              <td class="num"><.failed row={stage} /></td>
              <td class="num">
                <.quantity text={stage.p95_us && format_microseconds(stage.p95_us)} />
                <small :if={stage.p95_us}>{timed(stage)}</small>
              </td>
              <td class="num"><.value text={format_percent(stage.busy)} /></td>
            <% end %>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp waiting(assigns) do
    ~H"""
    <span class={@count && queue_level(@count)}>
      <.value text={@count && format_number(@count)} />
    </span>
    """
  end

  defp failed(assigns) do
    ~H"""
    <span class={failed_level(@row)}><.value text={rate(@row.failed_per_min)} /></span>
    """
  end

  defp columns(columns, true), do: columns
  defp columns(columns, false), do: Enum.reject(columns, &(elem(&1, 0) in @counted))

  defp pipeline_value(row, "pipeline"), do: row.pipeline
  defp pipeline_value(row, "node"), do: row.node
  defp pipeline_value(row, "processes"), do: row.process_count
  defp pipeline_value(row, "waiting"), do: row.message_queue_len
  defp pipeline_value(row, "messages"), do: row.messages_per_min
  defp pipeline_value(row, "failed"), do: row.failed_per_min
  defp pipeline_value(row, "busiest"), do: with(%{busy: busy} <- busiest_stage(row), do: busy)

  defp stage_value(stage, "stage"), do: name(stage)
  defp stage_value(stage, "options"), do: options(stage.options)
  defp stage_value(stage, "processes"), do: stage.process_count
  defp stage_value(stage, "waiting"), do: stage.message_queue_len
  defp stage_value(stage, "messages"), do: stage.messages_per_min
  defp stage_value(stage, "failed"), do: stage.failed_per_min
  defp stage_value(stage, "p95"), do: stage.p95_us
  defp stage_value(stage, "busy"), do: stage.busy

  defp name(%{stage: "producers"}), do: "Producers"
  defp name(%{stage: "processors"}), do: "Processors"
  defp name(%{stage: "batcher", key: key}), do: "Batcher #{key}"
  defp name(%{stage: "batch_processors", key: key}), do: "Batch processors #{key}"

  defp timed(%{stage: "processors"}), do: "a message"
  defp timed(%{stage: "batch_processors"}), do: "a batch"

  defp options(options) do
    [
      options[:module],
      options[:allowed_messages] &&
        "at most #{format_number(options.allowed_messages)} messages in " <>
          format_duration(options.interval_ms),
      batch_size(options[:batch_size]),
      options[:batch_timeout_ms] && "batch timeout #{format_duration(options.batch_timeout_ms)}",
      options[:max_demand] && "max demand #{format_number(options.max_demand)}",
      options[:min_demand] && "min demand #{format_number(options.min_demand)}",
      options[:partitioned] && "partitioned"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp batch_size(nil), do: nil
  defp batch_size("function"), do: "batch size from a function"
  defp batch_size(size), do: "batch size #{format_number(size)}"

  # Fewer than its concurrency run while some restart.
  defp processes(%{process_count: nil, concurrency: concurrency}),
    do: "– of #{format_number(concurrency)}"

  defp processes(%{process_count: count, concurrency: count}), do: format_number(count)

  defp processes(stage),
    do: "#{format_number(stage.process_count)} of #{format_number(stage.concurrency)}"

  defp busiest(row) do
    with %{busy: busy} = stage <- busiest_stage(row),
         do: "#{name(stage)}, #{format_percent(busy)}"
  end

  # nil when none did anything.
  defp busiest_stage(row) do
    row.stages
    |> Enum.filter(&(&1.busy not in [nil, 0.0]))
    |> Enum.max_by(& &1.busy, fn -> nil end)
  end

  defp failed_level(%{failed: failed}) when failed in [nil, 0], do: nil

  # A batch can fail after its messages left the window, or before any were counted.
  defp failed_level(row), do: error_level(row.failed / max(row.messages, row.failed)) || :warn

  ## The map

  # A box for each stage, and an arrow for each way that messages go.
  defp map(stages) do
    boxes =
      for {stage, index} <- Enum.with_index(stages),
          do: %{id: "s#{index}", lines: lines(stage), level: level(stage), stage: stage}

    [producers, processors | batchers] = boxes

    to_batchers =
      for [batcher, batch_processors] <- Enum.chunk_every(batchers, 2),
          edge <- [
            {processors.id, :sends, batcher.id},
            {batcher.id, :sends, batch_processors.id}
          ],
          do: edge

    Flowchart.source(boxes, [{producers.id, :sends, processors.id} | to_batchers])
  end

  defp lines(stage) do
    [
      name(stage),
      stage.options[:module],
      Enum.join([running(stage) | List.wrap(busy(stage))], ", "),
      handled(stage),
      stage.message_queue_len not in [nil, 0] &&
        count(stage.message_queue_len, "message waiting", "messages waiting")
    ]
    |> Enum.filter(& &1)
  end

  defp running(%{process_count: count, concurrency: count}),
    do: count(count, "process", "processes")

  defp running(stage), do: "#{processes(stage)} processes"

  defp busy(%{busy: nil}), do: nil
  defp busy(%{busy: busy}), do: "#{format_percent(busy)} busy"

  defp handled(%{messages_per_min: nil}), do: nil
  defp handled(%{failed_per_min: nil} = stage), do: "#{rate(stage.messages_per_min)}/min"

  defp handled(stage),
    do: "#{rate(stage.messages_per_min)}/min, #{rate(stage.failed_per_min)} failed"

  defp level(stage) do
    levels = [failed_level(stage), queue_level(stage.message_queue_len || 0)]
    Enum.find([:hot, :warn], &(&1 in levels))
  end

  defp rate(nil), do: nil
  defp rate(rate), do: format_rate(rate)
end
