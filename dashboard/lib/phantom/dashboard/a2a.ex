defmodule Phantom.Dashboard.A2A do
  @moduledoc """
  The dashboard's A2A page: what other agents ask of yours, how often that fails and how
  long it takes, and whether the updates pushed to their webhooks arrive.

  It reads `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`, and whether your routers have agents. It never has what a message or an update says, or more of a webhook's URL
  than its host.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.A2A} id="a2a" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.A2AReader
  alias Phantom.Dashboard.Page

  @updates %{status: "Status", artifact: "Artifact", task: "Task", message: "Message"}

  @shown_first 10
  @shown_more 20
  @lists %{"requests" => :requests, "webhooks" => :webhooks, "failures" => :failures}
  @default_sorts %{
    requests: {"busiest_agent", :desc},
    webhooks: {"lost", :desc},
    failures: {"at", :desc}
  }

  @impl true
  def mount(socket) do
    limits = Map.new(@lists, fn {_name, list} -> {list, @shown_first} end)
    {:ok, assign(socket, limits: limits, sorts: @default_sorts)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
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
    do: Page.read(socket, :history, &A2AReader.read/2, %{"sorts" => socket.assigns.sorts})

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={history}
        id={@id}
        title="A2A"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@history}
      >
        <:meta :let={history}>
          <span :if={history.requests != []}>
            {count(sum(history.requests, :requests), "request", "requests")}
          </span>
          <span :if={history.webhooks != []}>
            {count(pushed(history.webhooks), "update", "updates")} pushed
          </span>
        </:meta>
        <%= cond do %>
          <% history.histories == [] -> %>
          <% recording_off?(history.histories) -> %>
            <.recording_off />
          <% true -> %>
            <.requests id={@id} history={history} limit={@limits.requests} myself={@myself} />
            <.webhooks id={@id} history={history} limit={@limits.webhooks} myself={@myself} />
            <.failures
              :if={history.webhooks != []}
              id={@id}
              history={history}
              limit={@limits.failures}
              myself={@myself}
            />
        <% end %>
        <.histories id={@id} read={history} />
      </.page>
    </div>
    """
  end

  defp sum(rows, key), do: rows |> Enum.map(& &1[key]) |> Enum.sum()
  defp pushed(webhooks), do: sum(webhooks, :updates) - sum(webhooks, :dropped)

  ## The requests

  defp requests(%{history: %{requests: [], without_agents: [_ | _]}} = assigns) do
    ~H"""
    <h2 class="title">Requests</h2>
    <p id={"#{@id}-no-agents"}>
      <%= for {router, n} <- Enum.with_index(@history.without_agents) do %>
        {if n > 0, do: "and"} <code>{router}</code>
      <% end %>
      {if length(@history.without_agents) == 1, do: "has", else: "have"} no A2A agents.
    </p>
    <p class="fine">Add one with <code>agent</code> in the router.</p>
    """
  end

  defp requests(%{history: %{requests: []}} = assigns) do
    ~H"""
    <h2 class="title">Requests</h2>
    <p>
      No A2A requests {in_history(@history)}{on_nodes_read(@history)}.
    </p>
    <p class="fine">
      Another agent's request shows here once it's answered. <code>Phantom.A2A.Plug</code>
      serves the agents in your router.
    </p>
    """
  end

  defp requests(%{history: %{requests: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">Requests</h2>
    <p
      :if={match?({"busiest_agent", _}, @history.sorts.requests)}
      id={"#{@id}-requests-order"}
      class="fine"
    >
      The agent with the most requests first.
    </p>
    <div class="scroll">
      <table id={"#{@id}-requests"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.requests}
              event="sort_requests"
              myself={@myself}
              columns={[
                {"agent", "Agent", nil},
                {"method", "Method", nil},
                {"requests", "Requests", "num"},
                {"failed", "Failed", "num"},
                {"p50", "p50", "num"},
                {"p95", "p95", "num"},
                {"p99", "p99", "num"}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <td class="wrap">{row.agent}</td>
            <td class="wrap"><code>{row.method}</code></td>
            <td class="num">{format_number(row.requests)}</td>
            <td class={["num", error_level(row.error_rate)]}>{format_percent(row.error_rate)}</td>
            <td :for={us <- [row.p50, row.p95, row.p99]} class="num">
              <.value text={us && took(us)} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="requests" shown={length(@rows)} total={@total} myself={@myself} />
    <p class="fine">
      A streamed request takes as long as its stream stays open. What a message says is never stored.
    </p>
    """
  end

  # A stream can stay open for minutes.
  defp took(us) when us < 10_000_000, do: format_microseconds(us)
  defp took(us), do: format_wait(us)

  ## The pushes

  defp webhooks(%{history: %{webhooks: []}} = assigns) do
    ~H"""
    <h2 class="title">Pushes, by webhook</h2>
    <p>
      No updates pushed to a webhook {in_history(@history)}{on_nodes_read(@history)}.
    </p>
    <p class="fine">
      A client asks for a task's updates on its webhook when the agent has <code>push_notifications: true</code>.
    </p>
    """
  end

  defp webhooks(%{history: %{webhooks: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">Pushes, by webhook</h2>
    <div class="scroll">
      <table id={"#{@id}-webhooks"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.webhooks}
              event="sort_webhooks"
              myself={@myself}
              columns={[
                {"host", "Webhook", nil},
                {"updates", "Updates", "num"},
                {"delivered", "Delivered", "num"},
                {"lost", "Lost", "num"},
                {"gave_up", "Gave up", "num"},
                {"dropped", "Dropped", "num"},
                {"retries", "Retries", "num"},
                {"last_delivered_at", "Last delivered", "num"}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={webhook <- @rows}>
            <td class="wrap"><.host name={webhook.host} /></td>
            <td class="num">{format_number(webhook.updates)}</td>
            <td class="num">{format_number(webhook.delivered)}</td>
            <td
              :for={lost <- [webhook.lost, webhook.gave_up, webhook.dropped]}
              class={["num", lost > 0 && "hot"]}
            >
              {format_number(lost)}
            </td>
            <td class="num">{format_number(webhook.retries)}</td>
            <td class="num">
              <.value text={ago(webhook.last_delivered_at, @history.read_at)} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="webhooks" shown={length(@rows)} total={@total} myself={@myself} />
    <p class="fine">
      Only a webhook's host is shown, since the rest of its URL can hold a secret. Lost: the ones
      given up on and the ones dropped, because 100 updates of the same task were already waiting
      for that webhook.
    </p>
    """
  end

  defp ago(nil, _read_at), do: nil
  defp ago(at, read_at), do: "#{format_age(at, read_at)} ago"

  defp failures(%{history: %{failures: []}} = assigns) do
    ~H"""
    <h2 class="title">Recent failed pushes</h2>
    <p>No push failed.</p>
    """
  end

  defp failures(%{history: %{failures: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">Recent failed pushes</h2>
    <div class="scroll">
      <table id={"#{@id}-failures"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@history.sorts.failures}
              event="sort_failures"
              myself={@myself}
              columns={[
                {"at", "Last try, UTC", nil},
                {"host", "Webhook", nil},
                {"task", "Task", nil},
                {"update", "Update", nil},
                {"answer", "Answer", nil},
                {"outcome", "Outcome", nil}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={push <- @rows}>
            <td>{format_unix(push.at, @history.read_at)}</td>
            <td class="wrap"><.host name={push.host} /></td>
            <td><code>{push.task}…</code></td>
            <td><.value text={updates()[push.update]} /></td>
            <td><.answer push={push} /></td>
            <td class={level(push.state)}>{outcome(push)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="failures" shown={length(@rows)} total={@total} myself={@myself} />
    """
  end

  defp host(%{name: nil} = assigns), do: ~H"<.value text={nil} />"
  defp host(assigns), do: ~H"<code>{@name}</code>"

  defp updates, do: @updates

  defp answer(assigns) do
    ~H"""
    <code :if={A2AReader.named_error?(@push)}>{A2AReader.answer(@push)}</code>
    <.value :if={!A2AReader.named_error?(@push)} text={A2AReader.answer(@push)} />
    """
  end

  defp level(:delivered), do: nil
  defp level(:gave_up), do: :hot
  defp level(:failed), do: :warn

  defp outcome(%{state: :delivered, attempt: attempt}), do: "Delivered on try #{attempt}"

  # An application that delivers it can leave out which try it was, or how many are left.
  defp outcome(%{state: :gave_up, attempt: nil}), do: "Gave up"

  defp outcome(%{state: :gave_up, attempt: attempt}),
    do: "Gave up after #{count(attempt, "try", "tries")}"

  defp outcome(%{attempt: nil}), do: "Failed"
  defp outcome(%{attempt: attempt, retries_left: nil}), do: "Failed on try #{attempt}"

  defp outcome(%{attempt: attempt, retries_left: left}),
    do: "Failed on try #{attempt} of #{attempt + left}"

  ## In words

  # Other entries can have pushed these out of the history.
  defp in_history(%{histories: histories}),
    do: if(entries?(histories), do: "in the history", else: "yet")
end
