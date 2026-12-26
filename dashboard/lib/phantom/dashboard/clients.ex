defmodule Phantom.Dashboard.Clients do
  @moduledoc """
  The dashboard's Clients page: who connects, by the name and version each client gives
  and the protocol version agreed with it, with their live sessions, how many calls they
  made and how often those fail.

  A client names itself, so a name isn't proof of who called.

  The calls are from `Phantom.Dashboard.History`, which records nothing until you turn on
  `:capture`. The live sessions are the ones Phantom knows now. With one node picked, they're
  those with their stream on it, and those without a stream that made calls there.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Clients} id="clients" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.SessionReader

  @impl true
  def mount(socket), do: {:ok, assign(socket, sorts: %{clients: {"calls", :desc}})}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("turn_page", %{"to" => to}, socket),
    do: {:noreply, Page.turn(socket, :clients, to, &read/2)}

  def handle_event("sort", %{"by" => by}, socket),
    do: {:noreply, socket |> Page.toggle_sort(:clients, by) |> read(1)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: read(socket, Page.number(socket, :clients))

  defp read(%{assigns: %{sorts: sorts}} = socket, page) do
    args = %{"page" => page, "sorts" => sorts}
    Page.read(socket, :clients, &SessionReader.clients/2, args)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={clients}
        id={@id}
        title="Clients"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@clients}
      >
        <:meta :let={clients}>
          <span :if={clients.total > 0 and not recording_off?(clients.histories)}>
            {count(clients.total, "client", "clients")}
          </span>
        </:meta>
        <%= cond do %>
          <% clients.histories == [] -> %>
          <% recording_off?(clients.histories) -> %>
            <.recording_off />
          <% clients.total == 0 -> %>
            <p>{none(clients)}{if clients.errors != [], do: " on the nodes that answered"}.</p>
          <% true -> %>
            <.by_name id={@id} clients={clients} myself={@myself} />
            <.protocols :if={clients.calls > 0} id={@id} clients={clients} />
        <% end %>
        <.histories id={@id} read={clients} />
      </.page>
    </div>
    """
  end

  defp none(%{complete_since: nil}), do: "No clients in the history"

  defp none(%{complete_since: since, read_at: read_at}),
    do: "No client has called since #{format_unix(since, read_at)} UTC"

  defp by_name(assigns) do
    ~H"""
    <div class="scroll">
      <table id={"#{@id}-by-name"}>
        <thead>
          <tr>
            <.sort_headers
              sort={@clients.sorts.clients}
              myself={@myself}
              columns={[
                {"name", "Client", nil},
                {"version", "Version", nil},
                {"protocol", "Protocol", nil},
                {"live", "Live sessions", "num"},
                {"calls", "Calls", "num"},
                {"failed", "Failed", "num"},
                {"last_at", "Last call", "num"}
              ]}
            />
          </tr>
        </thead>
        <tbody>
          <tr :for={client <- @clients.rows}>
            <td class="wrap">
              {client.name}<span :if={!client.name} class="mute">Gave no name</span>
            </td>
            <td><.value text={client.version} /></td>
            <td><.value text={client.protocol} /></td>
            <td class="num">
              {if client.keeps_sessions?, do: format_number(client.live)}
              <span :if={!client.keeps_sessions?} class="mute">Keeps none</span>
            </td>
            <td class="num">{format_number(client.calls)}</td>
            <td class={["num", error_level(client.error_rate)]}>
              <.value text={format_percent(client.error_rate)} />
            </td>
            <td class="num">
              <.value text={client.last_at && "#{format_age(client.last_at, @clients.read_at)} ago"} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.turn_page
      id={"#{@id}-rows"}
      before={@clients.before}
      shown={length(@clients.rows)}
      total={@clients.total}
      myself={@myself}
    >
      clients
    </.turn_page>
    """
  end

  defp protocols(assigns) do
    ~H"""
    <h2 class="title">Calls by protocol version</h2>
    <ul id={"#{@id}-protocols"} class="bars">
      <li :for={{protocol, calls} <- @clients.protocols}>
        <span>{protocol || "Not known"}</span>
        <svg aria-hidden="true">
          <rect width={"#{Float.round(calls / @clients.calls * 100, 1)}%"} height="100%" />
        </svg>
        <span class="num">{format_number(calls)}</span>
      </li>
    </ul>
    """
  end
end
