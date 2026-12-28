defmodule Phantom.Dashboard.Ports do
  @moduledoc """
  The dashboard's Ports page: a node's ports and sockets, with their addresses
  and how many bytes wait to be sent, on request the bytes in and out per second,
  and any one of them in detail. In the dashboard, a port's owner and links lead to
  their processes.

  It never shows what a port sends or receives, a program's arguments, or of a
  TLS certificate more than its subject.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Ports} id="ports" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_rows: 500]}` to list more than 100.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.PortDetail
  alias Phantom.Dashboard.PortReader
  alias Phantom.Tools.Runtime

  @default_sort {"queue_size", :desc}
  @rates ~w[input output]

  # Each sort measures again, so it's short.
  @window_ms to_timeout(second: 1)

  @impl true
  def mount(socket) do
    {:ok, assign(socket, port: nil, base_path: nil, sort: @default_sort, measuring: false)}
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("open_port", %{"port" => port, "node" => node}, socket),
    do: {:noreply, Page.update(%{port: port, selected: node}, socket, &read/1)}

  def handle_event("close_port", _params, socket),
    do: {:noreply, Page.update(%{port: nil}, socket, &read/1)}

  def handle_event("start_measuring", _params, socket),
    do: {:noreply, socket |> assign(measuring: true, sort: {"input", :desc}) |> read()}

  def handle_event("stop_measuring", _params, socket),
    do: {:noreply, socket |> assign(measuring: false) |> read()}

  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name node type state local_address peer_address queue_size] or by in @rates,
      do: {:noreply, socket |> assign(sort: toggle_sort(socket.assigns.sort, by)) |> read()}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{port: nil, measuring: measuring, runtime_opts: opts}} = socket) do
    window_ms = if measuring, do: window_ms(opts), else: 0

    socket
    |> assign(sort: measured_sort(socket.assigns.sort, window_ms))
    |> Page.read_sorted(:ports, &read_ports(&1, &2, window_ms), @default_sort)
  end

  defp read(%{assigns: %{port: port}} = socket),
    do: Page.read(socket, :detail, &PortReader.on_each_node/2, %{"port" => port})

  # The rates' headers stay until the rows are read without a window, and can be picked.
  defp measured_sort({by, _direction}, 0) when by in @rates, do: @default_sort
  defp measured_sort(sort, _window_ms), do: sort

  # With its window, for the rows to keep until they're read with another.
  defp read_ports(args, opts, window_ms) do
    args = Map.put(args, "window_ms", window_ms)

    with {:ok, result} <- args |> Runtime.ports(opts) |> Page.without_count_note(),
         do: {:ok, Map.put(result, :window_ms, window_ms)}
  end

  defp window_ms(runtime_opts), do: Page.window_ms(runtime_opts, @window_ms)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.one_port :if={@port} {assigns} />
      <.ports :if={!@port} {assigns} />
    </div>
    """
  end

  defp one_port(assigns) do
    ~H"""
    <.page
      :let={result}
      id={@id}
      title={@port}
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      picker={false}
      myself={@myself}
      result={@detail}
    >
      <:controls>
        <button type="button" phx-click="close_port" phx-target={@picker_target}>All ports</button>
      </:controls>
      <PortDetail.port_detail port={@port} result={result} base_path={@base_path} />
    </.page>
    """
  end

  defp ports(assigns) do
    ~H"""
    <.page
      :let={ports}
      id={@id}
      title="Ports"
      nodes={@nodes}
      selected={@selected}
      picker_target={@picker_target}
      myself={@myself}
      result={@ports}
    >
      <:meta :let={ports}>
        <span :if={ports.rows != []}>{summary(ports)}</span>
        <span :if={ports.window_ms > 0}>measured for {format_duration(ports.window_ms)}</span>
      </:meta>
      <:controls>
        <.measure
          :if={window_ms(@runtime_opts) > 0}
          measuring={@measuring}
          window_ms={window_ms(@runtime_opts)}
          myself={@myself}
        />
      </:controls>
      <div :if={ports.rows != []} class="scroll">
        <table>
          <thead>
            <tr>
              <.sort_header by="name" sort={ports.sort} myself={@myself}>Name</.sort_header>
              <.sort_header :if={@selected == "all"} by="node" sort={ports.sort} myself={@myself}>
                Node
              </.sort_header>
              <.sort_header by="type" sort={ports.sort} myself={@myself}>Type</.sort_header>
              <.sort_header by="state" sort={ports.sort} myself={@myself}>State</.sort_header>
              <.sort_header by="local_address" sort={ports.sort} myself={@myself}>Local</.sort_header>
              <.sort_header by="peer_address" sort={ports.sort} myself={@myself}>Peer</.sort_header>
              <.sort_header by="queue_size" sort={ports.sort} myself={@myself} class="num">
                Queue
              </.sort_header>
              <.sort_header
                :for={{by, title} <- rates(ports)}
                by={by}
                sort={ports.sort}
                myself={@myself}
                class="num"
              >
                {title}
              </.sort_header>
            </tr>
          </thead>
          <tbody>
            <tr :for={port <- ports.rows}>
              <td class="wrap">
                <.name port={port} ref={PortReader.ref(port)} target={@picker_target} />
              </td>
              <td :if={@selected == "all"}>{port.node}</td>
              <td>{port_type(port)}</td>
              <td>{port_state(port.state)}</td>
              <td>{port.local_address}</td>
              <td>{port.peer_address}</td>
              <td class="num">
                <.quantity :if={port.queue_size} text={format_bytes(port.queue_size)} />
              </td>
              <td :for={{by, _title} <- rates(ports)} class="num">
                <.quantity :if={rate = per_s(port, by)} text={format_bytes(rate)} />
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.page>
    """
  end

  defp measure(%{measuring: true} = assigns) do
    ~H"""
    <button type="button" phx-click="stop_measuring" phx-target={@myself}>Stop measuring</button>
    """
  end

  defp measure(assigns) do
    ~H"""
    <button type="button" phx-click="start_measuring" phx-target={@myself}>
      Measure traffic for {format_duration(@window_ms)}
    </button>
    """
  end

  defp rates(%{window_ms: 0}), do: []
  defp rates(_measured), do: [{"input", "In/s"}, {"output", "Out/s"}]

  # A node on 0.10.0-rc.1 doesn't measure them.
  defp per_s(port, "input"), do: port[:input_per_s]
  defp per_s(port, "output"), do: port[:output_per_s]

  defp name(%{ref: nil} = assigns), do: ~H"<code>{@port.name}</code>"

  defp name(assigns) do
    ~H"""
    <button
      type="button"
      class="link"
      phx-click="open_port"
      phx-value-port={@ref}
      phx-value-node={@port.node}
      phx-target={@target}
    >
      <code>{@port.name}</code>
    </button>
    """
  end

  defp summary(%{rows: rows, total: total} = ports) when length(rows) < total,
    do: "#{top(ports, "", "")} ports and sockets, #{first(ports.sort)}"

  defp summary(ports), do: count(ports.total, "port or socket", "ports and sockets")

  defp first({"queue_size", :asc}), do: "fewest bytes waiting first"
  defp first({"queue_size", :desc}), do: "most bytes waiting first"
  defp first({"input", :asc}), do: "fewest bytes in per second first"
  defp first({"input", :desc}), do: "most bytes in per second first"
  defp first({"output", :asc}), do: "fewest bytes out per second first"
  defp first({"output", :desc}), do: "most bytes out per second first"
  defp first({"local_address", direction}), do: "#{end_of(direction)} local address first"
  defp first({"peer_address", direction}), do: "#{end_of(direction)} peer address first"
  defp first({text, :asc}), do: "#{text}s from A to Z"
  defp first({text, :desc}), do: "#{text}s from Z to A"

  defp end_of(:asc), do: "lowest"
  defp end_of(:desc), do: "highest"
end
