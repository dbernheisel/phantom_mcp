defmodule Phantom.Dashboard.Ports do
  @moduledoc """
  The dashboard's Ports page: a node's ports and sockets, with their addresses
  and how many bytes wait to be sent.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Ports} id="ports" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[max_rows: 500]}` to list more than 100.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :ports, &read_ports/2)
  defp read_ports(args, opts), do: args |> Runtime.ports(opts) |> Page.without_count_note()

  @impl true
  def render(assigns) do
    ~H"""
    <div>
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
                <td class="wrap"><code>{port.name}</code></td>
                <td :if={@selected == "all"}>{port.node}</td>
                <td>{type(port)}</td>
                <td>{state(port.state)}</td>
                <td>{port.local_address}</td>
                <td>{port.peer_address}</td>
                <td class="num">{port.queue_size && format_bytes(port.queue_size)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </.page>
    </div>
    """
  end

  defp summary(%{rows: rows, total: total} = ports) when length(rows) < total,
    do: "#{top(ports, "", "")} ports and sockets, most bytes waiting first"

  defp summary(ports), do: count(ports.total, "port or socket", "ports and sockets")

  # A Unix domain socket has a path for an address.
  defp type(%{local_address: "/" <> _}), do: "unix"
  defp type(%{type: "stream"}), do: "tcp"
  defp type(%{type: "dgram"}), do: "udp"
  defp type(%{type: type}), do: type

  defp state(nil), do: nil

  # The runtime's drivers name the same states differently, several at a time.
  defp state(states) do
    cond do
      "connected" in states -> "connected"
      "listen" in states or "listening" in states -> "listening"
      "bound" in states -> "bound"
      true -> Enum.join(states, ", ")
    end
  end
end
