defmodule Phantom.Dashboard.OS do
  @moduledoc """
  The dashboard's OS page: the machine's CPU load and use, memory, swap and
  disks, from OTP's `os_mon`. It never starts `os_mon`. When `os_mon` isn't
  running, it says how to add it.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.OS} id="os" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @cpu_ms to_timeout(second: 1)

  @doc false
  # Whether this node can show the page. Another node may differ.
  def available?, do: is_pid(Process.whereis(:os_mon_sup))

  @doc false
  def how_to_add do
    "The OS page reads the machine's memory, disks and CPU through os_mon, which this " <>
      "application doesn't start. Add :os_mon to extra_applications in mix.exs."
  end

  @impl true
  def mount(socket), do: {:ok, assign(socket, sort: {"used", :desc})}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event("sort", %{"by" => by}, socket) when by in ~w[disk size used],
    do: {:noreply, assign(socket, sort: toggle_sort(socket.assigns.sort, by))}

  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket),
    do:
      Page.read(socket, :os, &Runtime.os(&1, Page.whole_lists(&2)), %{
        "window_ms" => cpu_ms(socket.assigns.runtime_opts)
      })

  defp cpu_ms(runtime_opts), do: Page.window_ms(runtime_opts, @cpu_ms)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={os}
        id={@id}
        title="OS"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@os}
      >
        <:meta :let={os}><span :if={summary(os)}>{summary(os)}</span></:meta>
        <section :for={row <- os.rows}>
          <h2>{row.node}</h2>
          <dl>
            <dt>CPU load 1 / 5 / 15 min</dt>
            <dd>{load(row)}</dd>
            <dt>CPU use (2 samples, {format_duration(cpu_ms(@runtime_opts))})</dt>
            <dd>{percent(row.cpu_percent)}</dd>
            <dt>System memory</dt>
            <dd>{memory(row.memory)}</dd>
            <dt>Swap</dt>
            <dd>{swap(row.swap)}</dd>
          </dl>
          <div :if={row.disks != []} class="scroll">
            <table>
              <thead>
                <tr>
                  <.sort_headers
                    rows={row.disks}
                    sort={@sort}
                    myself={@myself}
                    columns={[{"disk", "Disk", nil}, {"size", "Size", nil}, {"used", "Used", "num"}]}
                  />
                </tr>
              </thead>
              <tbody>
                <tr :for={disk <- sort_rows(row.disks, @sort, &value(&1, @sort))}>
                  <td class="wrap"><code>{disk.mounted_on}</code></td>
                  <td>{format_bytes(disk.total_bytes)}</td>
                  <td class="num">{percent(disk.used_percent)}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </.page>
    </div>
    """
  end

  defp value(disk, {"disk", _direction}), do: disk.mounted_on
  defp value(disk, {"size", _direction}), do: disk.total_bytes
  defp value(disk, {"used", _direction}), do: disk.used_percent

  # A node that didn't answer may run it.
  defp summary(%{rows: [], errors: [_ | _]}), do: nil
  defp summary(%{rows: []}), do: "os_mon isn't running"
  defp summary(%{rows: [_row]}), do: "os_mon running"
  defp summary(%{rows: rows}), do: "os_mon running on #{length(rows)} nodes"

  defp load(%{load_1m: nil, load_5m: nil, load_15m: nil}), do: "not reported"

  defp load(row),
    do: Enum.map_join([row.load_1m, row.load_5m, row.load_15m], " / ", &(&1 || "?"))

  defp percent(nil), do: "not reported"
  defp percent(percent), do: "#{percent}%"

  # Some systems report what's free, but not what's available, which counts
  # caches that can be given up.
  defp memory(%{total_bytes: total, available_bytes: available, free_bytes: free}),
    do: used(total, available || free)

  defp memory(nil), do: "not reported"

  defp swap(%{total_bytes: total, free_bytes: free}), do: used(total, free)
  defp swap(nil), do: "not reported"

  defp used(total, left) when is_integer(total) and is_integer(left),
    do: "#{format_bytes(total - left)} of #{format_bytes(total)}"

  defp used(_total, _left), do: "not reported"
end
