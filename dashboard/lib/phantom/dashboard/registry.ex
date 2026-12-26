defmodule Phantom.Dashboard.Registry do
  @moduledoc """
  The dashboard's Registry page: the tools, prompts and resources that each MCP router
  has now, with whether the router or the running application added it, how often it was
  called and when last. It also has the names that clients called and no router has.

  What exists is from `Phantom.Cache`, on each node. The calls are from
  `Phantom.Dashboard.History`, which records nothing until you turn on `:capture`.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Registry} id="registry" />

  Give it `runtime_opts` to wait longer or less for each node, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.RegistryReader

  @kinds [
    tools: {"Tool", "Tools", "tool", "tools"},
    prompts: {"Prompt", "Prompts", "prompt", "prompts"},
    resources: {"Resource", "Resources", "resource", "resources"}
  ]
  @kind_names Enum.map(@kinds, fn {kind, _words} -> to_string(kind) end)

  @rows_per_page 100

  # By name when there's one router.
  @default_sort {"router", :asc}

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       kind: :tools,
       page: nil,
       sort: @default_sort,
       not_here_sort: {"last_at", :desc}
     )}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("show_kind", %{"kind" => kind}, socket) when kind in @kind_names,
    do: {:noreply, assign(socket, kind: String.to_existing_atom(kind), page: nil)}

  def handle_event("turn_page", %{"to" => to}, socket) when to in ["previous", "next"] do
    %{registry: registry, kind: kind, page: page, selected: selected} = socket.assigns
    items = if registry.ok?, do: registry.result.kinds[kind].items, else: []
    page = page(page, selected, items)
    {:noreply, assign(socket, page: {selected, if(to == "next", do: page + 1, else: page - 1)})}
  end

  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name router added_by node calls last_at] do
    sort = socket.assigns |> shown_sort() |> toggle_sort(by)
    {:noreply, socket |> assign(sort: sort, page: nil) |> read()}
  end

  def handle_event("sort_not_here", %{"by" => by}, socket) when by in ~w[name calls last_at] do
    sort = toggle_sort(socket.assigns.not_here_sort, by)
    {:noreply, socket |> assign(not_here_sort: sort) |> read()}
  end

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: assigns} = socket) do
    sorts = %{
      "sort" => Page.sort(assigns, @default_sort),
      "not_here_sort" => assigns.not_here_sort
    }

    Page.read(socket, :registry, &RegistryReader.read/2, sorts)
  end

  # A page sorted by a column that it doesn't have now is in its default order.
  defp shown_sort(%{registry: registry} = assigns) do
    sort = Page.sort(assigns, @default_sort)
    if registry.ok?, do: RegistryReader.sorted_by(sort, registry.result.routers), else: sort
  end

  # Of the node picked, as another's rows start at the first page. A read can have
  # fewer rows than the one before.
  defp page({node, page}, node, items),
    do: page |> min(ceil(length(items) / @rows_per_page)) |> max(1)

  defp page(_first, _node, _items), do: 1

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={registry}
        id={@id}
        title="Registry"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@registry}
      >
        <:meta :let={registry}>
          <.routers :if={registry.routers != []} routers={registry.routers} />
        </:meta>
        <%= cond do %>
          <% registry.histories == [] -> %>
          <% registry.routers == [] -> %>
            <p>No MCP router has had a request on {where(registry)} yet.</p>
            <p class="fine">
              A router's tools, prompts and resources show here from its first request.
            </p>
          <% true -> %>
            <.kinds registry={registry} picked={@kind} myself={@myself} />
            <.recording_off_here :if={recording_off?(registry.histories)} />
            <.items
              id={@id}
              registry={registry}
              kind={@kind}
              page={page(@page, @selected, registry.kinds[@kind].items)}
              myself={@myself}
            />
            <.not_here id={@id} registry={registry} kind={@kind} myself={@myself} />
        <% end %>
        <.histories id={@id} read={registry} />
      </.page>
    </div>
    """
  end

  defp routers(%{routers: [router]} = assigns) do
    assigns = assign(assigns, router: router)
    ~H"<span><code>{@router}</code></span>"
  end

  defp routers(assigns), do: ~H|<span>{count(length(@routers), "router", "routers")}</span>|

  defp where(%{errors: [_ | _]}), do: "the nodes that answered"
  defp where(%{picked: "all"}), do: "any node"
  defp where(%{picked: node}), do: node

  defp recording_off_here(assigns) do
    ~H"""
    <p>Phantom isn't recording calls, so Calls and Last called are empty.</p>
    <.how_to_record />
    """
  end

  defp kinds(assigns) do
    assigns = assign(assigns, kinds: @kinds)

    ~H"""
    <div class="tabs" role="group" aria-label="Kind">
      <button
        :for={{kind, {_, title, _, _}} <- @kinds}
        type="button"
        aria-pressed={to_string(kind == @picked)}
        phx-click="show_kind"
        phx-value-kind={kind}
        phx-target={@myself}
      >
        {title}
        <span class={@registry.kinds[kind].partial > 0 && "warn"}>{how_many(@registry.kinds[kind])}</span>
      </button>
    </div>
    """
  end

  defp how_many(%{items: items, partial: 0}), do: format_number(length(items))

  defp how_many(%{partial: 1} = kind),
    do: how_many(%{kind | partial: 0}) <> ", one not on every node"

  defp how_many(%{partial: partial} = kind),
    do: "#{how_many(%{kind | partial: 0})}, #{format_number(partial)} not on every node"

  ## What exists

  defp items(%{registry: registry, kind: kind, page: page} = assigns) do
    %{items: all, shared?: shared?} = registry.kinds[kind]
    before = (page - 1) * @rows_per_page

    assigns =
      assign(assigns,
        words: @kinds[kind],
        total: length(all),
        before: before,
        rows: Enum.slice(all, before, @rows_per_page),
        shared?: shared?,
        all_nodes?: registry.picked == "all",
        routers?: length(registry.routers) > 1,
        recorded?: not recording_off?(registry.histories)
      )

    ~H"""
    <p :if={@total == 0}>{none(@registry.routers, @words)}</p>
    <div :if={@total > 0} class="scroll">
      <table id={"#{@id}-items"}>
        <thead>
          <tr>
            <.sort_header by="name" sort={@registry.sort} myself={@myself}>
              {elem(@words, 0)}
            </.sort_header>
            <.sort_header :if={@routers?} by="router" sort={@registry.sort} myself={@myself}>
              Router
            </.sort_header>
            <.sort_header by="added_by" sort={@registry.sort} myself={@myself}>
              Added by
            </.sort_header>
            <.sort_header :if={@all_nodes?} by="node" sort={@registry.sort} myself={@myself}>
              Nodes
            </.sort_header>
            <.sort_header by="calls" sort={@registry.sort} myself={@myself} class="num">
              Calls
            </.sort_header>
            <.sort_header by="last_at" sort={@registry.sort} myself={@myself} class="num">
              Last called
            </.sort_header>
          </tr>
        </thead>
        <tbody>
          <tr :for={item <- @rows}>
            <td class="wrap"><code>{item.name}</code></td>
            <td :if={@routers?} class="wrap"><code>{item.router}</code></td>
            <td>{if item.by_router?, do: "The router", else: "The running app"}</td>
            <.on :if={@all_nodes?} item={item} />
            <td class="num"><.value text={if @recorded?, do: format_number(item.calls)} /></td>
            <td class="num">
              <.last_called item={item} recorded?={@recorded?} read_at={@registry.read_at} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <.turn_page
      id={"#{@id}-rows"}
      before={@before}
      shown={length(@rows)}
      total={@total}
      myself={@myself}
    >
      {elem(@words, 3)}
    </.turn_page>
    <p :if={@shared? and @recorded?} class="fine">
      The history doesn't say which router a call was for, so a name that more than one has
      shows the calls of every router that has it.
    </p>
    <ul :if={@registry.not_loaded != []} id={"#{@id}-not-loaded"} class="fine">
      <li :for={{router, nodes} <- @registry.not_loaded}>
        <code>{router}</code>
        has had no request on <.nodes nodes={nodes} />, so what it has there isn't known.
      </li>
    </ul>
    """
  end

  defp none([_router], {_, _, _, many}), do: "This router has no #{many}."
  defp none(_routers, {_, _, _, many}), do: "These routers have no #{many}."

  # Among the nodes that have its router.
  defp on(%{item: %{on: [_node], missing_on: []}} = assigns),
    do: ~H"<td><.nodes nodes={@item.on} /></td>"

  defp on(%{item: %{missing_on: []}} = assigns), do: ~H"<td>All {length(@item.on)}</td>"

  defp on(%{item: %{on: [_node]}} = assigns),
    do: ~H|<td class="warn">Only <.nodes nodes={@item.on} /></td>|

  defp on(assigns), do: ~H|<td class="warn">Not on <.nodes nodes={@item.missing_on} /></td>|

  defp nodes(assigns), do: ~H|<code>{Enum.join(@nodes, ", ")}</code>|

  defp last_called(%{recorded?: false} = assigns), do: ~H"<.value text={nil} />"
  defp last_called(%{item: %{last_at: nil}} = assigns), do: ~H"Not in history"
  defp last_called(assigns), do: ~H"{format_age(@item.last_at, @read_at)} ago"

  ## What doesn't

  defp not_here(%{registry: registry, kind: kind} = assigns) do
    %{not_here: rows, not_here_total: total} = registry.kinds[kind]
    assigns = assign(assigns, words: @kinds[kind], rows: rows, total: total)

    ~H"""
    <%= if @rows != [] do %>
      <h2 class="title">Called, but not here</h2>
      <div class="scroll">
        <table id={"#{@id}-not-here"}>
          <thead>
            <tr>
              <.sort_header
                :for={
                  {by, title, class} <- [
                    {"name", elem(@words, 0), nil},
                    {"calls", "Calls", "num"},
                    {"last_at", "Last called", "num"}
                  ]
                }
                by={by}
                sort={@registry.not_here_sort}
                myself={@myself}
                event="sort_not_here"
                class={class}
              >
                {title}
              </.sort_header>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={call <- @rows}>
              <td class="wrap">
                <code :if={call.name}>{call.name}</code><span :if={!call.name} class="mute">No name</span>
              </td>
              <td class="num">{format_number(call.calls)}</td>
              <td class="num">{format_age(call.last_at, @registry.read_at)} ago</td>
              <td class="after-num">{why(call, @kind)}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={length(@rows) < @total} class="fine">
        The {shown_first(@registry.not_here_sort, length(@rows))}, of {format_number(@total)}.
      </p>
    <% end %>
    """
  end

  defp shown_first({"name", :asc}, shown), do: "first #{shown} by name"
  defp shown_first({"name", :desc}, shown), do: "last #{shown} by name"
  defp shown_first({"calls", :asc}, shown), do: "#{shown} called least"
  defp shown_first({"calls", :desc}, shown), do: "#{shown} called most"
  defp shown_first({"last_at", :asc}, shown), do: "#{shown} called longest ago"
  defp shown_first({"last_at", :desc}, shown), do: "#{shown} called last"

  defp why(%{name: nil}, _kind), do: "A client sent none"
  defp why(_call, :resources), do: "Removed, or a client has the URI wrong"
  defp why(_call, _kind), do: "Removed, or a client has the name wrong"
end
