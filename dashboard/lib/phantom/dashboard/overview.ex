defmodule Phantom.Dashboard.Overview do
  @moduledoc """
  The dashboard's Overview page: a node's memory, I/O and run queues.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Overview} id="overview" />
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Tools.Runtime

  @impl true
  def mount(socket), do: {:ok, socket |> assign(selected: to_string(node())) |> read()}

  @impl true
  def handle_event("select_node", %{"node" => node}, socket),
    do: {:noreply, socket |> assign(selected: node) |> read()}

  defp read(socket) do
    args = %{"nodes" => [socket.assigns.selected]}

    socket
    |> assign(nodes: connected_nodes())
    |> assign_async(:memory, fn -> read_memory(args) end, reset: true)
  end

  defp read_memory(args) do
    with {:ok, memory} <- Runtime.memory(args), do: {:ok, %{memory: memory}}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="page">
      <.page_header id={@id} title="Overview" nodes={@nodes} selected={@selected} target={@myself} />
      <.async_result :let={memory} assign={@memory}>
        <:loading>
          <p>Loading…</p>
        </:loading>
        <:failed>
          <p role="alert">Couldn't read the runtime.</p>
        </:failed>
        <p :for={error <- memory.errors} role="alert">{error.node}: {error.error}</p>
        <p :if={memory.truncated}>Showing {length(memory.rows)} of {memory.total} nodes.</p>
        <section :for={row <- memory.rows}>
          <h2>{row.node}</h2>
          <dl>
            <dt>Total memory</dt>
            <dd>{format_bytes(row.memory.total)}</dd>
            <dt>Processes</dt>
            <dd>{format_bytes(row.memory.processes)}</dd>
            <dt>ETS</dt>
            <dd>{format_bytes(row.memory.ets)}</dd>
            <dt>Binary</dt>
            <dd>{format_bytes(row.memory.binary)}</dd>
            <dt>Atoms</dt>
            <dd>{format_bytes(row.memory.atom)}</dd>
            <dt>Total I/O in / out</dt>
            <dd>{format_bytes(row.io_input_bytes)} / {format_bytes(row.io_output_bytes)}</dd>
            <dt>Run queue, CPU</dt>
            <dd>{row.cpu_run_queue}</dd>
            <dt>Run queue, I/O</dt>
            <dd>{row.io_run_queue}</dd>
          </dl>
        </section>
      </.async_result>
    </div>
    """
  end
end
