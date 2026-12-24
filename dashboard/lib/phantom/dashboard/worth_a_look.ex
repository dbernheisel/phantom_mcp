defmodule Phantom.Dashboard.WorthALook do
  @moduledoc """
  The dashboard's first page, Worth a look: what needs someone on the connected
  nodes, worst first, and below it what was checked and found fine.

  The [Runtime Dashboard guide](https://hexdocs.pm/phantom_mcp/runtime_dashboard.html#worth-a-look)
  lists what counts as a finding.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.WorthALook} id="worth-a-look" />

  There, a finding has no link to the page behind it. Give it `runtime_opts` to
  read with options of `Phantom.Tools.Runtime`, such as
  `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Findings
  alias Phantom.Dashboard.Page

  @impl true
  def mount(socket), do: {:ok, assign(socket, base_path: nil, count_to: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1, "all")}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  # Each read has a higher number than those before it, which can end later.
  defp read(socket) do
    count_to = socket.assigns.count_to
    number = System.unique_integer([:monotonic])

    Page.read(socket, :findings, fn args, opts ->
      {count, result} = read_findings(args, opts)
      if count_to, do: send(count_to, {:runtime_findings, number, count})
      {:ok, result}
    end)
  end

  # Every node, whichever is picked: a node's memory is compared with the
  # others', and the sidebar counts the findings on all of them.
  defp read_findings(%{"nodes" => [picked]}, opts) do
    readings = picked |> Page.every_node() |> Findings.read(opts)
    found = Findings.all(readings)
    shown = for finding <- found, picked in ["all", finding.node], do: finding
    shown_readings = for {node, _reads} = read <- readings, picked in ["all", node], do: read

    result = %{
      found: shown,
      checked: Findings.checked(shown_readings, shown),
      asked: length(readings),
      notes: [],
      errors: []
    }

    {length(found), result}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={result}
        id={@id}
        title="Worth a look"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@findings}
      >
        <:meta :let={result}><span>{summary(result, @selected)}</span></:meta>
        <ol :if={result.found != []} class="findings">
          <li :for={finding <- result.found}>
            <span class={["urgency", finding.level]}>{urgency(finding.level)}</span>
            <p>
              <%= for part <- finding.text do %>
                <.part part={part} />
              <% end %>
            </p>
            <span class="mute">{finding.node}</span>
            <.link :if={@base_path} patch={behind(@base_path, finding)}>{finding.open}</.link>
          </li>
        </ol>
        <p class="mute">{result.checked.fine}</p>
        <ul :if={result.checked.unchecked != []} class="notes">
          <li :for={sentence <- result.checked.unchecked}>{sentence}</li>
        </ul>
      </.page>
    </div>
    """
  end

  defp part(%{part: {:code, _name}} = assigns), do: ~H"<code>{elem(@part, 1)}</code>"
  defp part(assigns), do: ~H"{@part}"

  defp behind(base_path, finding),
    do: page_path(base_path, %{path: finding.page}, finding.node, finding.process)

  defp summary(%{found: found} = result, selected) do
    findings =
      if found == [], do: "No findings", else: count(length(found), "finding", "findings")

    "#{findings} on #{where(result, selected)}"
  end

  defp where(%{asked: asked}, "all"), do: count(asked, "node", "nodes")
  defp where(_result, node), do: node

  defp urgency(:hot), do: "Act now"
  defp urgency(:warn), do: "Soon"
  defp urgency(nil), do: "To know"
end
