defmodule Phantom.Dashboard.Ports do
  @moduledoc """
  The dashboard's Ports page: a node's ports and sockets, with their addresses
  and how many bytes wait to be sent, and any one of them in detail. In the
  dashboard, a port's owner and links lead to their processes.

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

  @impl true
  def mount(socket), do: {:ok, assign(socket, port: nil, base_path: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("open_port", %{"port" => port, "node" => node}, socket),
    do: {:noreply, Page.update(%{port: port, selected: node}, socket, &read/1)}

  def handle_event("close_port", _params, socket),
    do: {:noreply, Page.update(%{port: nil}, socket, &read/1)}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(%{assigns: %{port: nil}} = socket), do: Page.read(socket, :ports, &read_ports/2)

  defp read(%{assigns: %{port: port}} = socket),
    do: Page.read(socket, :detail, &PortReader.on_each_node/2, %{"port" => port})

  defp read_ports(args, opts), do: args |> Runtime.ports(opts) |> Page.without_count_note()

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
      </:meta>
      <div :if={ports.rows != []} class="scroll">
        <table>
          <thead>
            <tr>
              <th>Name</th>
              <th :if={@selected == "all"}>Node</th>
              <th>Type</th>
              <th>State</th>
              <th>Local</th>
              <th>Peer</th>
              <th class="num">Queue</th>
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
              <td class="num">{port.queue_size && format_bytes(port.queue_size)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </.page>
    """
  end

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
    do: "#{top(ports, "", "")} ports and sockets, most bytes waiting first"

  defp summary(ports), do: count(ports.total, "port or socket", "ports and sockets")
end
