defmodule Phantom.Dashboard.System do
  @moduledoc """
  The dashboard's System page: every application loaded, with its processes, their
  memory and messages waiting, its version and whether it's started, the versions of
  OTP and Elixir, and the architecture.

  It counts the processes when it opens, apart from the rest, and again on
  **Recount processes**. Each count looks at every process of the node.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.System} id="system" />

  It shows no environment variables until you name them. It shows their values
  as they are, so never name a secret:

      <.live_component
        module={Phantom.Dashboard.System}
        id="system"
        runtime_opts={[env_keys: ["RELEASE_NAME"]]}
      />

  `runtime_opts` takes the other options of `Phantom.Tools.Runtime` too.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @name {"name", "Application", nil}
  @measures [
    {"count", "Processes", "num"},
    {"memory", "Memory", "num"},
    {"message_queue_len", "Messages waiting", "num"}
  ]
  @about [{"description", "Description", nil}, {"started", "Started", nil}]

  # What the runtime names the processes that belong to no application.
  @no_application "(none)"

  @impl true
  def mount(socket), do: {:ok, assign(socket, sort: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name count memory message_queue_len version description started] do
    %{sort: sort, counts: counts} = socket.assigns
    {:noreply, assign(socket, sort: sort |> shown_sort(counted?(counts)) |> toggle_sort(by))}
  end

  def handle_event("recount", _params, socket), do: {:noreply, count_processes_async(socket)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket) do
    socket
    |> Page.read(:system, &Runtime.system(&1, Page.whole_lists(&2)))
    |> count_processes_async()
  end

  # `Page.read/5` counts in a process of its own, with `assign_async/4`. When that ends,
  # LiveView sets `@counts` and the page shows them. The list doesn't wait for it, and stays
  # when the processes can't be counted.
  defp count_processes_async(socket),
    do: Page.read(socket, :counts, &count_by_node/2, %{"group_by" => "application"})

  # Each node apart, as one read of them all doesn't say whose processes it cut.
  defp count_by_node(%{"nodes" => [picked]} = args, opts) do
    nodes = if picked == "all", do: Page.every_node(picked), else: [picked]
    by_node = nodes |> Page.read_each(&count_node/2, args, opts) |> Map.new()
    rows = Enum.flat_map(by_node, fn {_node, result} -> result.rows end)
    {:ok, %{by_node: by_node, processes: Enum.sum_by(rows, & &1.count)}}
  end

  defp count_node(args, opts), do: Page.read_whole(&Runtime.processes/2, args, opts)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={system}
        id={@id}
        title="System"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@system}
      >
        <:meta :let={system}>
          <span :if={system.rows != []}>{summary(system.rows)}</span>
          <span :if={counted?(@counts)}>{counted(@counts.result)}</span>
        </:meta>
        <:controls>
          <button type="button" phx-click={!@counts.loading && "recount"} phx-target={@myself}>
            {if @counts.loading, do: "Counting…", else: "Recount processes"}
          </button>
        </:controls>
        <p :if={@counts.failed} role="alert">
          Couldn't count the processes. {if @counts.ok?, do: "These are the counts from before."}
        </p>
        <section :for={row <- system.rows}>
          <h2>
            {row.node} <span :if={length(system.rows) > 1}>{applications(row)}</span>
          </h2>
          <p :if={problem = problem(@counts, row.node)} role="alert">{problem}</p>
          <ul :if={notes(@counts, row.node) != []} class="notes">
            <li :for={note <- notes(@counts, row.node)}>{note}</li>
          </ul>
          <.application_table
            applications={row.applications}
            counts={node_counts(@counts, row.node)}
            sort={@sort}
            myself={@myself}
          />
          <p :if={@counts.loading && !node_counts(@counts, row.node)} role="status" class="mute">
            Counting each application's processes…
          </p>
          <dl>
            <dt>Architecture</dt>
            <dd>{row.system_architecture}</dd>
            <dt>OTP / Elixir</dt>
            <dd>{row.otp_release} / {row.elixir_version}</dd>
            <dt>Environment</dt>
            <dd :if={row.env == %{}}>none named in :env_keys</dd>
            <dd :for={{name, value} <- Enum.sort(row.env)}>{variable(name, value)}</dd>
          </dl>
        </section>
      </.page>
    </div>
    """
  end

  defp application_table(%{counts: counts} = assigns) do
    assigns =
      assign(assigns,
        rows: rows(assigns.applications, counts),
        sort: shown_sort(assigns.sort, counts != nil),
        columns: columns(counts != nil)
      )

    ~H"""
    <div class="scroll">
      <table>
        <thead>
          <tr>
            <.sort_headers rows={@rows} sort={@sort} myself={@myself} columns={@columns} />
          </tr>
        </thead>
        <tbody>
          <tr :for={app <- sort_rows(@rows, @sort, &value(&1, @sort))}>
            <td>
              <code :if={app.name}>{app.name}</code>
              <span :if={!app.name} class="mute">No application</span>
            </td>
            <%= if @counts do %>
              <td :if={app.count} class="num">{format_number(app.count)}</td>
              <td :if={!app.count} class="num mute">{if @counts.whole?, do: "none", else: "–"}</td>
              <td class="num"><.quantity :if={app.memory} text={format_bytes(app.memory)} /></td>
              <td class="num">
                {if app.message_queue_len, do: format_number(app.message_queue_len)}
              </td>
            <% end %>
            <td class={@counts && "after-num"}>{app.version}</td>
            <td class="wrap">{app.description}</td>
            <td>{started(app.started)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp columns(false), do: [@name, {"version", "Version", nil} | @about]
  defp columns(true), do: [@name | @measures] ++ [{"version", "Version", "after-num"} | @about]

  defp shown_sort(sort, false = counted?),
    do: shown_sort(sort, columns(counted?), {"name", :asc})

  defp shown_sort(sort, true = counted?),
    do: shown_sort(sort, columns(counted?), {"memory", :desc})

  # A node's counts by application, and whether every process was looked at. Nil without any.
  defp node_counts(counts, node) do
    with %{rows: [_ | _] = rows, notes: notes} <- of_node(counts, node),
         do: %{by_application: Map.new(rows, &{&1.key, &1}), whole?: notes == []},
         else: (_uncounted -> nil)
  end

  defp notes(counts, node) do
    case of_node(counts, node) do
      %{notes: notes} -> notes
      nil -> []
    end
  end

  defp of_node(%{ok?: true, result: %{by_node: by_node}}, node), do: by_node[node]
  defp of_node(_uncounted, _node), do: nil

  defp counted?(counts), do: counts.ok? and counts.result.processes > 0

  defp rows(applications, nil), do: applications

  defp rows(applications, %{by_application: counts}) do
    rows = for app <- applications, do: Map.merge(app, measures(counts[app.name]))

    case counts do
      %{@no_application => count} -> [Map.merge(no_application(), measures(count)) | rows]
      _each_has_one -> rows
    end
  end

  defp measures(nil), do: %{count: nil, memory: nil, message_queue_len: nil}
  defp measures(count), do: Map.take(count, [:count, :memory, :message_queue_len])

  defp no_application do
    %{name: nil, version: nil, description: "Started outside every application", started: nil}
  end

  defp problem(%{loading: nil} = counts, node) do
    with %{errors: [error | _]} <- of_node(counts, node),
         do: "Couldn't count the processes: #{missing_node(error, counts.result.took_ms)}",
         else: (_answered -> nil)
  end

  defp problem(_counting, _node), do: nil

  defp counted(%{processes: processes, read_at: read_at}) do
    "#{count(processes, "process", "processes")}, " <>
      "counted at #{Calendar.strftime(read_at, "%H:%M:%S")} UTC"
  end

  defp value(app, {"name", _direction}), do: app.name
  defp value(%{version: nil}, {"version", _direction}), do: nil
  defp value(app, {"version", _direction}), do: numbers_apart(app.version)
  defp value(app, {"description", _direction}), do: app.description
  defp value(app, {"started", _direction}), do: app.started
  defp value(app, {"count", _direction}), do: app.count
  defp value(app, {"memory", _direction}), do: app.memory
  defp value(app, {"message_queue_len", _direction}), do: app.message_queue_len

  defp started(nil), do: nil
  defp started(true), do: "yes"
  defp started(false), do: "no"

  defp summary([row]), do: applications(row)
  defp summary(rows), do: count(length(rows), "node", "nodes")

  # The list can be cut to fit. The count never is.
  defp applications(%{applications: shown, application_count: count})
       when length(shown) < count,
       do: "#{length(shown)} of #{count(count, "application", "applications")}"

  defp applications(%{application_count: count}),
    do: count(count, "application", "applications")

  defp variable(name, nil), do: "#{name} isn't set"
  defp variable(name, value), do: "#{name}=#{value}"
end
