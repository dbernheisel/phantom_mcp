defmodule Phantom.Dashboard.Errors do
  @moduledoc """
  The dashboard's Errors page: the errors a node logged, grouped by who failed,
  where and why, the latest first. It shows an exception's module and never its
  message, which can hold a process's state.

  Without a `Phantom.Tools.Runtime.ErrorBuffer` in your supervision tree, it
  has only the errors logged in the second it listens for.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Errors} id="errors" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[buffer: MyApp.ErrorBuffer]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @default_sort {"last_at", :desc}

  @impl true
  def mount(socket), do: {:ok, assign(socket, sort: @default_sort)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  # Not while it reads, as Refresh: without an ErrorBuffer, a second read finds the first
  # one listening, and has no errors.
  def handle_event("sort", _params, %{assigns: %{errors: %{loading: loading}}} = socket)
      when loading != nil,
      do: {:noreply, socket}

  def handle_event("sort", %{"by" => by}, socket) when by in ~w[why where node count last_at],
    do: {:noreply, socket |> assign(sort: toggle_sort(socket.assigns.sort, by)) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read_sorted(socket, :errors, &Runtime.errors/2, @default_sort)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={errors}
        id={@id}
        title="Errors"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@errors}
      >
        <:meta :let={errors}>
          <span :if={errors.total > 0}>
            {count(errors.total, "kind of error", "kinds of errors")}
          </span>
        </:meta>
        <p :if={errors.rows == [] and errors.errors == []}>No errors.</p>
        <p :if={errors.rows == [] and errors.errors != [] and @selected == "all"}>
          No errors on the nodes that answered.
        </p>
        <div :if={errors.rows != []} class="scroll">
          <table>
            <thead>
              <tr>
                <.sort_header by="why" sort={errors.sort} myself={@myself}>Error</.sort_header>
                <.sort_header by="where" sort={errors.sort} myself={@myself}>Where</.sort_header>
                <.sort_header :if={@selected == "all"} by="node" sort={errors.sort} myself={@myself}>
                  Node
                </.sort_header>
                <.sort_header by="count" sort={errors.sort} myself={@myself} class="num">
                  Count
                </.sort_header>
                <.sort_header by="last_at" sort={errors.sort} myself={@myself}>
                  Last seen, UTC
                </.sort_header>
              </tr>
            </thead>
            <tbody>
              <tr :for={error <- errors.rows}>
                <td class="wrap">
                  <code class="bad">{error.why}</code>
                  <span :if={error.who}>in <code>{error.who}</code></span>
                </td>
                <td class="wrap"><code>{error.where}</code></td>
                <td :if={@selected == "all"}>{error.node}</td>
                <td class="num">{error.count}</td>
                <td>
                  <time datetime={error.last_at}>{seen_at(error.last_at, errors.read_at)}</time>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end

  defp seen_at(iso8601, read_at) do
    {:ok, at, _offset} = DateTime.from_iso8601(iso8601)
    format_time(at, read_at)
  end
end
