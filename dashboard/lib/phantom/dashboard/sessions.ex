defmodule Phantom.Dashboard.Sessions do
  @moduledoc """
  The dashboard's Sessions page: the MCP sessions that are live, under the node that has
  their stream or took their last call, with their client, age, last call and how many
  calls they made.

  The sessions and their streams are the ones Phantom knows now. The calls are from
  `Phantom.Dashboard.History`, which records nothing until you turn on `:capture`.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Sessions} id="sessions" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.SessionReader

  @impl true
  def mount(socket), do: {:ok, assign(socket, clients_path: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("turn_page", %{"to" => to}, socket),
    do: {:noreply, Page.turn(socket, :sessions, to, &read/2)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: read(socket, Page.number(socket, :sessions))

  defp read(socket, page),
    do: Page.read(socket, :sessions, &SessionReader.sessions/2, %{"page" => page})

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={sessions}
        id={@id}
        title="Sessions"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@sessions}
      >
        <:meta :let={sessions}>
          <span :if={sessions.total > 0 and not recording_off?(sessions.histories)}>
            {count(sessions.total, "live session", "live sessions")}, {open_streams(sessions.streams)}
          </span>
        </:meta>
        <%= cond do %>
          <% sessions.histories == [] -> %>
          <% recording_off?(sessions.histories) -> %>
            <.recording_off />
          <% sessions.total == 0 -> %>
            <p>No live sessions{where(sessions)}.</p>
            <p class="fine">
              Clients on protocol 2026-07-28 don't keep a session. They're under
              <.clients path={@clients_path} />.
            </p>
          <% true -> %>
            <.live id={@id} sessions={sessions} myself={@myself} />
        <% end %>
        <.histories id={@id} read={sessions} />
      </.page>
    </div>
    """
  end

  defp clients(%{path: nil} = assigns), do: ~H"Clients"
  defp clients(assigns), do: ~H"<.link patch={@path}>Clients</.link>"

  defp where(%{errors: [_ | _]}), do: " on the nodes that answered"
  defp where(%{picked: "all"}), do: nil
  defp where(%{picked: node}), do: " on #{node}"

  defp live(assigns) do
    ~H"""
    <div class="scroll">
      <table id={"#{@id}-live"}>
        <thead>
          <tr>
            <th>Session</th>
            <th>Client</th>
            <th class="num">Age</th>
            <th class="num">Last activity</th>
            <th class="after-num">Stream</th>
            <th class="num">Calls</th>
          </tr>
        </thead>
        <tbody :for={[%{node: node} | _] = rows <- Enum.chunk_by(@sessions.rows, & &1.node)}>
          <tr class="group">
            <th colspan="6" scope="rowgroup">
              <code :if={node}>{node}</code>{if !node, do: "No node"}
              <span>{on_node(@sessions, node)}</span>
            </th>
          </tr>
          <tr :for={session <- rows}>
            <td><code>…{session.id}</code></td>
            <td class="wrap">
              <%= if session.client do %>
                {session.client}
              <% else %>
                <span class="mute">Gave no name</span>
              <% end %>
            </td>
            <td class="num">
              <.value text={session.started_at && format_age(session.started_at, @sessions.read_at)} />
            </td>
            <td class="num"><.last_activity session={session} sessions={@sessions} /></td>
            <td class="after-num">
              {if session.stream?, do: "Open"}<span :if={!session.stream?} class="mute">None</span>
            </td>
            <td class="num">{format_number(session.calls)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <.turn_page
      id={"#{@id}-rows"}
      before={@sessions.before}
      shown={length(@sessions.rows)}
      total={@sessions.total}
      myself={@myself}
    >
      sessions
    </.turn_page>
    """
  end

  defp on_node(%{nodes: %{nil => {sessions, _streams}}} = read, nil) do
    {have, their} = if sessions == 1, do: {"It has", "its"}, else: {"They have", "their"}
    # One that didn't answer can have them.
    where = if read.errors == [], do: "the history has", else: "the nodes that answered have"

    "#{count(sessions, "session", "sessions")}. #{have} no stream, and #{where} none of #{their} calls"
  end

  defp on_node(%{nodes: nodes}, node) do
    {sessions, streams} = nodes[node]
    "#{count(sessions, "session", "sessions")}, #{open_streams(streams)}"
  end

  defp open_streams(streams), do: count(streams, "open stream", "open streams")

  defp last_activity(
         %{session: %{last_at: nil, started_at: started_at}, sessions: sessions} = assigns
       ) do
    assigns = assign(assigns, since: sessions.complete_since)

    cond do
      is_nil(started_at) or is_nil(assigns.since) ->
        ~H"<.value text={nil} />"

      started_at < assigns.since ->
        ~H"before {format_unix(@since, @sessions.read_at)} UTC"

      true ->
        ~H|<span class="mute">No calls yet</span>|
    end
  end

  defp last_activity(assigns), do: ~H"{format_age(@session.last_at, @sessions.read_at)} ago"
end
