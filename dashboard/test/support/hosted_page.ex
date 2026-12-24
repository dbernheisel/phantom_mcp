defmodule Phantom.DashboardTest.HostedPage do
  # A page an application made for LiveDashboard, with each callback that
  # PageBuilder has. Its events have the names that the dashboard's own have.
  use Phoenix.LiveDashboard.PageBuilder

  @impl true
  def init(opts), do: {:ok, Map.new(opts), module: Phantom.Tools.Runtime}

  @impl true
  def menu_link(%{title: title}, %{modules: modules}) do
    if Phantom.Tools.Runtime in modules, do: {:ok, title}, else: :skip
  end

  @impl true
  def mount(params, session, socket) do
    {:ok, assign(socket, session: session, mounted: params, refreshed: 0, events: [], pages: 3)}
  end

  @impl true
  def handle_params(params, uri, socket),
    do: {:noreply, assign(socket, params: params, uri: uri)}

  @impl true
  def handle_event("tell", _params, socket) do
    send(self(), :told)
    {:noreply, socket}
  end

  def handle_event(event, _params, socket),
    do: {:noreply, update(socket, :events, &[event | &1])}

  @impl true
  def handle_info(:told, socket), do: {:noreply, update(socket, :events, &["told" | &1])}

  @impl true
  def handle_refresh(socket), do: {:noreply, update(socket, :refreshed, &(&1 + 1))}

  @impl true
  def render(assigns) do
    ~H"""
    <p id="session">{@session.title} on {@page.node}, {@pages} pages</p>
    <p id="mounted">{@mounted["page"]} {@mounted["node"]}</p>
    <p id="params">{@params["page"]} {@params["search"]} {@page.params["search"]}</p>
    <p id="kill">{inspect(@page.allow_destructive_actions)}</p>
    <p id="refreshed">{@refreshed}, tick {@page.tick}</p>
    <p id="events">{Enum.join(@events, " ")}</p>
    <button :for={event <- ~w[refresh open_page select_node show tell]} phx-click={event}>
      {event}
    </button>
    <button id="info" phx-click="show_info" phx-value-info={encode_pid(self())}>Process</button>
    <.live_table id="table" dom_id="table" page={@page} title="Rows" row_fetcher={&fetch_rows/2}>
      <:col field={:number} sortable={:desc} />
      <:col field={:name} sortable={:asc} />
    </.live_table>
    <.live_nav_bar id="nav" page={@page}>
      <:item name="first">First</:item>
      <:item name="second">Second</:item>
    </.live_nav_bar>
    """
  end

  defp fetch_rows(%{search: search, sort_by: by, sort_dir: direction}, _node) do
    rows =
      for {name, number} <- Enum.with_index(~w[apple banana cherry]),
          search == nil or name =~ search,
          do: %{name: name, number: number}

    {Enum.sort_by(rows, & &1[by], direction), length(rows)}
  end
end
