defmodule Phantom.Dashboard.AuthFailures do
  @moduledoc """
  The dashboard's Auth failures page: the requests that were turned away for where they came
  from, who sent them or their size, counted by reason, and the latest ones.

  It reads the auth failures of `Phantom.Dashboard.History.list/1`. It shows who was turned away, so it's off,
  and nothing is recorded for it, until you turn it on beside `:capture`:

      config :phantom_mcp_dashboard, :history, capture: true, auth_failures: true

  It has the origins that were refused, and never a token or another header.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.AuthFailures} id="auth-failures" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.AuthFailuresReader
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Dashboard.Page

  @shown_first 10
  @shown_more 20
  @lists %{"reasons" => :reasons, "recent" => :recent}
  @default_sorts %{reasons: {"requests", :desc}, recent: {"at", :desc}}

  @doc false
  def available?, do: History.auth_failures?()

  @doc false
  def how_to_add,
    do: "It shows who was turned away, so it stays off until your application turns it on."

  @impl true
  def mount(socket), do: {:ok, assign(socket, limit: @shown_first, sorts: @default_sorts)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("show_more", %{"list" => "recent"}, socket),
    do: {:noreply, update(socket, :limit, &(&1 + @shown_more))}

  def handle_event("sort_" <> name, %{"by" => by}, socket) when is_map_key(@lists, name),
    do: {:noreply, socket |> Page.toggle_sort(@lists[name], by) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{sorts: sorts}} = socket),
    do: Page.read(socket, :rejections, &AuthFailuresReader.read/2, %{"sorts" => sorts})

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={rejections}
        id={@id}
        title="Auth failures"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@rejections}
      >
        <:meta :let={rejections}>
          <span :if={rejections.recent != []}>
            {count(length(rejections.recent), "request", "requests")} turned away
          </span>
        </:meta>
        <%= cond do %>
          <% not rejections.on? -> %>
            <p><b>Auth failures is off</b></p>
            <p>{how_to_add()}</p>
            <.how_to_turn_on />
          <% rejections.histories == [] -> %>
          <% recording_off?(rejections.histories) -> %>
            <p>Phantom isn't recording the requests it turns away.</p>
            <p>Turn it on in your configuration. Requests from before then aren't shown.</p>
            <.how_to_turn_on />
          <% rejections.recent == [] -> %>
            <p id={"#{@id}-none"}>
              No request was turned away{since(rejections)}.
            </p>
          <% true -> %>
            <.reasons id={@id} rejections={rejections} myself={@myself} />
            <.recent id={@id} rejections={rejections} limit={@limit} myself={@myself} />
        <% end %>
        <.histories id={@id} read={rejections} />
      </.page>
    </div>
    """
  end

  defp how_to_turn_on(assigns) do
    ~H"""
    <details>
      <summary>How to turn it on</summary>
      <pre>config :phantom_mcp_dashboard, :history, capture: true, auth_failures: true</pre>
      <p class="fine">
        Then restart the application. The history keeps the origins that were refused, and never
        a token or another header.
      </p>
    </details>
    """
  end

  # A node that doesn't record them has a line of its own below.
  defp since(rejections) do
    case HistoryReader.complete_since(rejections.histories) do
      nil -> " on the nodes that record it"
      at -> " since #{format_unix(at, rejections.read_at)} UTC#{on_nodes_read(rejections)}"
    end
  end

  defp reasons(assigns) do
    ~H"""
    <div class="scroll">
      <table id={"#{@id}-reasons"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@rejections.sorts.reasons}
              event="sort_reasons"
              myself={@myself}
              columns={[
                {"reason", "Reason", nil},
                {"status", "Answer", "num"},
                {"requests", "Requests", "num"},
                {"last_at", "Last", "num"},
                {"decided_by", "Decided by", nil}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rejections.reasons}>
            <td class="wrap"><.reason reason={row.reason} /></td>
            <td class="num"><.value text={row.status} /></td>
            <td class="num">{format_number(row.requests)}</td>
            <td class="num">{format_age(row.last_at, @rejections.read_at)} ago</td>
            <td><.decided_by who={AuthFailuresReader.decided_by(row.reason)} /></td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp recent(%{rejections: %{recent: all}} = assigns) do
    assigns = assign(assigns, rows: Enum.take(all, assigns.limit), total: length(all))

    ~H"""
    <h2 class="title">Recent</h2>
    <div class="scroll">
      <table id={"#{@id}-recent"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@rejections.sorts.recent}
              event="sort_recent"
              myself={@myself}
              columns={[
                {"at", "Time, UTC", nil},
                {"reason", "Reason", nil},
                {"path", "Path", nil},
                {"origin", "Origin", nil},
                {"node", "Node", nil}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={request <- @rows}>
            <td>{format_unix(request.at, @rejections.read_at)}</td>
            <td class="wrap"><.reason reason={request.reason} /></td>
            <td class="wrap"><.sent text={request.path} /></td>
            <td class="wrap"><.sent text={request.origin} /></td>
            <td><code>{request.node}</code></td>
          </tr>
        </tbody>
      </table>
    </div>
    <.show_more id={@id} list="recent" shown={length(@rows)} total={@total} myself={@myself} />
    <p class="fine">
      An origin that was refused is shown, so you can see which site to allow. A token or another
      header is never kept.
    </p>
    """
  end

  defp reason(%{reason: reason} = assigns) do
    assigns = assign(assigns, text: AuthFailuresReader.in_words(reason))
    ~H"{@text}<code :if={!@text}>{@reason}</code>"
  end

  defp decided_by(%{who: "Your router's connect/2"} = assigns),
    do: ~H"Your router's <code>connect/2</code>"

  defp decided_by(assigns), do: ~H"{@who}"

  defp sent(%{text: nil} = assigns), do: ~H"<.value text={nil} />"
  defp sent(assigns), do: ~H"<code>{@text}</code>"
end
