defmodule Phantom.Dashboard.Overview do
  @moduledoc """
  The dashboard's Overview page: a node's uptime, memory, I/O and run queues, its
  processes, ports, atoms and ETS tables against their limits, how its memory
  changes over 5 seconds, and on request its allocators.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.Overview} id="overview" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @measured_ms to_timeout(second: 5)

  @allocators [
    {"name", "Allocator", nil},
    {"used_bytes", "In use", "num"},
    {"allocated_bytes", "Allocated", "num"},
    {"max_allocated_bytes", "Highest since start", "num"}
  ]

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, allocators: false, change: nil, sort: {"allocated_bytes", :desc})}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("allocators", params, socket) do
    socket = assign(socket, allocators: params["allocators"] == "true")
    {:noreply, read_memory(socket)}
  end

  # One sort for the table of each node.
  def handle_event("sort", %{"by" => by}, socket)
      when by in ~w[name used_bytes allocated_bytes max_allocated_bytes],
      do: {:noreply, assign(socket, sort: toggle_sort(socket.assigns.sort, by))}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  # The change takes seconds to measure, so the rest doesn't wait for it.
  defp read(socket) do
    window_ms = Page.window_ms(socket.assigns.runtime_opts, @measured_ms)

    socket
    |> read_memory()
    |> Page.read(:versions, &Runtime.system/2)
    |> assign(change_ms: window_ms)
    |> read_change(window_ms)
  end

  # The host can allow no window, with a `:max_window_ms` of 0.
  defp read_change(socket, 0), do: socket

  defp read_change(socket, window_ms),
    do: Page.read(socket, :change, &Runtime.memory/2, %{"window_ms" => window_ms})

  defp read_memory(socket) do
    args = %{"allocators" => socket.assigns.allocators}
    Page.read(socket, :memory, &Runtime.memory/2, args)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :columns, @allocators)

    ~H"""
    <div>
      <.page
        :let={memory}
        id={@id}
        title="Overview"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@memory}
      >
        <:meta>
          <span :if={@versions.ok? && @versions.result.rows != []}>{versions(@versions.result.rows)}</span>
        </:meta>
        <:controls>
          <form id={"#{@id}-allocators"} phx-change="allocators" phx-target={@myself}>
            <label>
              <input type="checkbox" name="allocators" value="true" checked={@allocators} />
              Allocators
            </label>
          </form>
        </:controls>
        <section :for={row <- memory.rows}>
          <h2>{row.node}</h2>
          <dl>
            <dt>Uptime</dt>
            <dd>{format_elapsed(row.uptime_ms * 1_000)}</dd>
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
            <dt>Process count</dt>
            <dd>{used(row.process_count, row[:process_limit])}</dd>
            <dt>Port count</dt>
            <dd>{used(row.port_count, row[:port_limit])}</dd>
            <dt>Atom count</dt>
            <dd>{used(row.atom_count, row[:atom_limit])}</dd>
            <dt>ETS table count</dt>
            <dd>{used(row.ets_count, row[:ets_limit])}</dd>
            <dt>Total I/O in / out</dt>
            <dd>{format_bytes(row.io_input_bytes)} / {format_bytes(row.io_output_bytes)}</dd>
            <dt>Run queue, CPU</dt>
            <dd>{row.cpu_run_queue}</dd>
            <dt>Run queue, I/O</dt>
            <dd>{row.io_run_queue}</dd>
            <dt :if={@change}>Memory change over {format_duration(@change_ms)}</dt>
            <dd :if={@change}>{change(@change, row.node)}</dd>
          </dl>
          <div :if={row[:allocators]} class="scroll">
            <table>
              <thead>
                <tr>
                  <.sort_headers
                    rows={row.allocators}
                    sort={@sort}
                    columns={@columns}
                    myself={@myself}
                  />
                </tr>
              </thead>
              <tbody>
                <tr :for={allocator <- sort_rows(row.allocators, @sort, &value(&1, @sort))}>
                  <td><code>{allocator.name}</code></td>
                  <td class="num"><.quantity text={format_bytes(allocator.used_bytes)} /></td>
                  <td class="num"><.quantity text={format_bytes(allocator.allocated_bytes)} /></td>
                  <td class="num">
                    <.quantity text={format_bytes(allocator.max_allocated_bytes)} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </.page>
    </div>
    """
  end

  defp value(allocator, {by, _direction}), do: allocator[String.to_existing_atom(by)]

  defp used(count, limit) when is_integer(limit) and limit > 0,
    do: "#{format_number(count)} of #{format_number(limit)} (#{format_percent(count / limit)})"

  # The runtime's rows have text for an atom.
  defp used(count, "unlimited"), do: "#{format_number(count)}, no limit"
  defp used(count, _missing), do: "#{format_number(count)}, limit not reported"

  # The versions the nodes run, which differ during an upgrade.
  defp versions(rows) do
    rows
    |> Enum.map(&"OTP #{&1.otp_release}, Elixir #{&1.elixir_version}")
    |> Enum.uniq()
    |> Enum.join("; ")
  end

  defp change(%{loading: loading}, _node) when loading != nil, do: "Measuring…"

  defp change(%{ok?: true, result: %{rows: rows}}, node) do
    case Enum.find(rows, &(&1.node == node)) do
      %{delta: %{memory: %{total: bytes}}} -> format_bytes_change(bytes)
      nil -> "not read"
    end
  end

  defp change(_failed, _node), do: "not read"
end
