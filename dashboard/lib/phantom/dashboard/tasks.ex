defmodule Phantom.Dashboard.Tasks do
  @moduledoc """
  The dashboard's Tasks page: the tasks that tools started, by the state Phantom last sent
  to a client, and the questions that wait for a client to answer, or did.

  It reads `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`. It never has a client's answer.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Tasks} id="tasks" />

  It opens on all nodes, as a client can ask any of them about a task. Give it
  `runtime_opts` to wait longer or less for each, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.TaskReader

  @states [
    stuck: "Stuck",
    working: "Working",
    input_required: "Needs input",
    failed: "Failed",
    completed: "Completed",
    cancelled: "Cancelled"
  ]
  @state_names ["all" | Enum.map(@states, fn {state, _title} -> to_string(state) end)]

  @shown_first 10
  @shown_more 20
  @lists %{"tasks" => :tasks, "waiting" => :waiting, "ended" => :ended}
  @default_sorts %{
    tasks: {"state", :asc},
    waiting: {"waiting", :desc},
    ended: {"ended_at", :desc}
  }

  @impl true
  def mount(socket) do
    limits = Map.new(@lists, fn {_name, list} -> {list, @shown_first} end)
    {:ok, assign(socket, state: "all", limits: limits, sorts: @default_sorts, trace_path: nil)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1, "all")}

  @impl true
  def handle_event("show_kind", %{"kind" => state}, socket) when state in @state_names do
    limits = %{socket.assigns.limits | tasks: @shown_first}
    {:noreply, assign(socket, state: state, limits: limits)}
  end

  def handle_event("show_more", %{"list" => name}, socket) when is_map_key(@lists, name) do
    {:noreply,
     update(socket, :limits, fn limits ->
       Map.update!(limits, @lists[name], &(&1 + @shown_more))
     end)}
  end

  def handle_event("sort_" <> name, %{"by" => by}, socket) when is_map_key(@lists, name),
    do: {:noreply, socket |> Page.toggle_sort(@lists[name], by) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket),
    do: Page.read(socket, :history, &TaskReader.read/2, %{"sorts" => socket.assigns.sorts})

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={history}
        id={@id}
        title="Tasks"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@history}
      >
        <:meta :let={history}>
          <span :if={history.tasks != []}>{count(length(history.tasks), "task", "tasks")}</span>
          <span :if={history.waiting != []}>
            {count(length(history.waiting), "question", "questions")} waiting
          </span>
        </:meta>
        <%= cond do %>
          <% history.histories == [] -> %>
          <% recording_off?(history.histories) -> %>
            <.recording_off />
          <% true -> %>
            <.tasks
              id={@id}
              history={history}
              state={@state}
              limit={@limits.tasks}
              others?={length(@nodes) > 1}
              myself={@myself}
            />
            <.waiting
              id={@id}
              history={history}
              limit={@limits.waiting}
              trace_path={@trace_path}
              myself={@myself}
            />
            <.ended
              id={@id}
              history={history}
              limit={@limits.ended}
              trace_path={@trace_path}
              myself={@myself}
            />
            <p id={"#{@id}-limits"} class="fine">
              Answers are never stored. A question that a tool asks without waiting for the answer isn't
              listed: on Calls, its call says that it asked the client a question. A question lapses when its
              time runs out and nothing says how it ended, such as when its node restarted. Phantom
              can't tell when a client gives up before then.
            </p>
        <% end %>
        <.histories id={@id} read={history} />
      </.page>
    </div>
    """
  end

  ## The tasks

  defp tasks(%{history: %{tasks: []}} = assigns) do
    ~H"""
    <p>
      No tasks yet{on_nodes_read(@history)}. A tool starts one by answering with <code>Phantom.Tasks</code>.
    </p>
    """
  end

  defp tasks(%{history: %{tasks: all, states: states}, state: state} = assigns) do
    tasks = if state == "all", do: all, else: Enum.filter(all, &(to_string(&1.state) == state))

    kinds =
      for {state, title} <- @states, do: {to_string(state), title, Map.get(states, state, 0)}

    assigns =
      assign(assigns,
        kinds: [{"all", "All", length(all)} | kinds],
        rows: Enum.take(tasks, assigns.limit),
        total: length(tasks)
      )

    ~H"""
    <div id={"#{@id}-state"} class="seg many" role="group" aria-label="State">
      <button
        :for={{state, title, tasks} <- @kinds}
        type="button"
        aria-pressed={to_string(state == @state)}
        phx-click="show_kind"
        phx-value-kind={state}
        phx-target={@myself}
      >
        {title} {format_number(tasks)}
      </button>
    </div>
    <p :if={@rows == []}>No task has this state.</p>
    <div :if={@rows != []} class="scroll">
      <table id={"#{@id}-tasks"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.tasks}
              event="sort_tasks"
              myself={@myself}
              columns={[
                {"id", "Task", nil},
                {"name", "Tool", nil},
                {"state", "State", nil},
                {"started_at", "Started", "num"},
                {"changed_at", "Last change", "num"},
                {"asked_at", "Last asked about", "num"}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={task <- @rows}>
            <td><code>{task.id}…</code></td>
            <td class="wrap"><.code text={task.name} /></td>
            <td class={task.state == :stuck && "warn"}>{states()[task.state]}</td>
            <td :for={at <- [task.started_at, task.changed_at, task.asked_at]} class="num">
              <.value text={at && "#{format_age(at, @history.read_at)} ago"} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="tasks" shown={length(@rows)} total={@total} myself={@myself} />
    <p class="fine">
      Your application stores its tasks, and Phantom doesn't, so a state is the one Phantom last sent to a client.
      <span :if={@history.picked != "all" and @others?}>Another node may have sent a newer one.</span>
      Stuck: still working, with no change for 10 minutes. Task IDs are cut short because a whole one
      gives access to the task.
    </p>
    """
  end

  defp states, do: @states

  ## The questions

  defp waiting(%{history: %{waiting: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">Waiting on a client</h2>
    <p :if={@rows == []}>{none_waiting(@history)}</p>
    <div :if={@rows != []} class="scroll">
      <table id={"#{@id}-waiting"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.waiting}
              event="sort_waiting"
              myself={@myself}
              columns={
                asked_columns() ++
                  [{"waiting", "Waiting", "num"}, {"expires_at", "Gives up in", "num"}]
              }
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={question <- @rows}>
            <.asked question={question} trace_path={@trace_path} />
            <td class="num">
              <.quantity text={format_wait(read_us(@history) - question.requested_at)} />
              <small>since {format_unix(question.requested_at, @history.read_at)} UTC</small>
            </td>
            <td class="num">
              <%= if question.expires_at do %>
                <.quantity text={format_wait(question.expires_at - read_us(@history))} />
                <small>at {format_unix(question.expires_at, @history.read_at)} UTC</small>
              <% else %>
                Never
              <% end %>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="waiting" shown={length(@rows)} total={@total} myself={@myself} />
    """
  end

  defp ended(%{history: %{ended: []}} = assigns), do: ~H""

  defp ended(%{history: %{ended: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">No longer waiting</h2>
    <div class="scroll">
      <table id={"#{@id}-ended"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.ended}
              event="sort_ended"
              myself={@myself}
              columns={
                asked_columns() ++
                  [
                    {"outcome", "Outcome", nil},
                    {"ended_at", "Ended", "num"},
                    {"waited", "Waited", "num"}
                  ]
              }
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={question <- @rows}>
            <.asked question={question} trace_path={@trace_path} />
            <td class={unanswered?(question) && "warn"}>{TaskReader.outcome(question)}</td>
            <td class="num">{format_unix(question.ended_at, @history.read_at)} UTC</td>
            <td class="num"><.quantity text={waited(TaskReader.waited_us(question))} /></td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="ended" shown={length(@rows)} total={@total} myself={@myself} />
    """
  end

  defp asked_columns do
    [
      {"question", "Question", nil},
      {"name", "Asked by", nil},
      {"client", "Client", nil},
      {"session", "Session", nil}
    ]
  end

  defp asked(assigns) do
    ~H"""
    <td class="wrap">{@question.message}<small>{asks_for(@question)}</small></td>
    <td>
      <.code text={@question.name} />
      <small :if={@question.request_id != ""}>Request {@question.request_id}</small>
    </td>
    <td class="wrap">
      {@question.client}<span :if={!@question.client} class="mute">Gave no name</span>
      <small>{@question.protocol}</small>
    </td>
    <td><.session ending={@question.session} path={@trace_path} /></td>
    """
  end

  defp asks_for(%{mode: :url, url_host: nil}), do: "Opens a page"
  defp asks_for(%{mode: :url, url_host: host}), do: "Opens a page on #{host}"
  defp asks_for(%{fields: ""}), do: "Form"
  defp asks_for(%{fields: fields}), do: "Form: #{fields}"

  defp session(%{ending: :none} = assigns), do: ~H|<span class="mute">Keeps none</span>|
  defp session(%{ending: nil} = assigns), do: ~H"<.value text={nil} />"
  defp session(assigns), do: ~H"<.session_id ending={@ending} path={@path} />"

  defp unanswered?(%{status: status, outcome: outcome}),
    do: status == :lapsed or outcome == :timeout

  defp waited(nil), do: nil
  defp waited(us), do: format_wait(us)

  defp read_us(%{read_at: read_at}), do: DateTime.to_unix(read_at, :microsecond)

  ## In words

  defp none_waiting(%{errors: [_ | _]}),
    do: "The nodes that answered have no question waiting on a client."

  defp none_waiting(%{picked: "all"}), do: "No question is waiting on a client."
  defp none_waiting(%{picked: node}), do: "#{node} has no question waiting on a client."

  defp code(%{text: nil} = assigns), do: ~H"<.value text={nil} />"
  defp code(assigns), do: ~H"<code>{@text}</code>"
end
