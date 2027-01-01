defmodule Phantom.Dashboard.Tracing do
  @moduledoc false
  # What the Call latency and Trace pages do the same. Opening a page, Refresh
  # and picking a node only ask whether a trace runs. A trace starts when its
  # form is sent, on each node picked, and the runtime runs one at a time there.
  #
  # LiveView sends a form's phx-change again when it reconnects, never its
  # phx-submit, so a deploy doesn't start a trace either.
  #
  # The dashboard passes `tracing`, its router's option. A page in a host's own
  # LiveView has none, and can trace, since the host chose to show it.
  use Phoenix.Component

  import Phantom.Dashboard.Components
  import Phoenix.LiveView, only: [assign_async: 4]

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime
  alias Phoenix.LiveView.AsyncResult

  @window_ms to_timeout(second: 5)
  @timeout to_timeout(second: 5)

  def update(assigns, socket, form) do
    socket
    |> assign_new(:tracing, fn -> true end)
    |> assign_new(:form, fn -> form end)
    |> assign_new(:problem, fn -> nil end)
    |> assign_new(:trace, fn -> %AsyncResult{} end)
    |> then(&Page.update(assigns, &1, fn socket -> read_status(socket) end))
  end

  @doc """
  Handles the page's events. `prepare` takes the form that was sent and returns
  what to run, `{:ok, runtime_function, args}`, or `{:error, problem}`.
  """
  def handle_event("change_target", params, socket, _prepare), do: put_form(socket, params)

  # Its form isn't shown then, but whoever can open the page can still send this.
  def handle_event("start_trace", _params, %{assigns: %{tracing: false}} = socket, _prepare),
    do: socket

  # The page runs one at a time too.
  def handle_event("start_trace", _params, %{assigns: %{trace: %{loading: loading}}} = socket, _)
      when loading not in [nil, false],
      do: socket

  def handle_event("start_trace", params, socket, prepare) do
    socket = put_form(socket, params)
    form = Map.new(socket.assigns.form, fn {name, value} -> {name, String.trim(value)} end)

    case prepare.(form) do
      {:ok, function, args} -> socket |> assign(problem: nil) |> start(function, args, form)
      {:error, problem} -> assign(socket, problem: problem, trace: %AsyncResult{})
    end
  end

  def handle_event(event, params, socket, _prepare),
    do: Page.handle_event(event, params, socket, &read_status/1)

  defp put_form(socket, params) do
    form = socket.assigns.form
    sent = for {name, "" <> _ = value} <- params, is_map_key(form, name), do: {name, value}
    assign(socket, form: Map.merge(form, Map.new(sent)))
  end

  ## Reading

  defp read_status(socket), do: Page.read(socket, :status, &status/2)

  defp status(%{"nodes" => names}, opts) do
    {answers, errors} =
      on_nodes(names, :erlang, :whereis, [Runtime.Trace], opts[:timeout] || @timeout)

    rows = for {node, pid} <- answers, do: %{node: node, running: is_pid(pid)}
    {:ok, %{rows: rows, total: length(rows), notes: [], errors: errors}}
  end

  defp start(socket, function, args, form) do
    %{selected: selected, runtime_opts: opts} = socket.assigns
    window_ms = window_ms(opts)
    args = Map.put(args, "window_ms", window_ms)
    timeout = (opts[:timeout] || @timeout) + window_ms
    opts = opts |> Page.whole_opts() |> Keyword.put(:calls, true)
    started_at = DateTime.utc_now()

    assign_async(
      socket,
      :trace,
      fn ->
        {answers, errors} = on_nodes([selected], Runtime, function, [args, opts], timeout)
        answers = for {node, answer} <- answers, do: {node, Page.whole(answer)}

        {:ok,
         %{
           trace: %{
             form: form,
             selected: selected,
             started_at: started_at,
             window_ms: window_ms,
             results: for({node, {:ok, result}} <- answers, do: Map.put(result, :node, node)),
             errors:
               errors ++ for({node, {:error, error}} <- answers, do: %{node: node, error: error})
           }
         }}
      end,
      reset: true
    )
  end

  defp window_ms(opts), do: Page.window_ms(opts, @window_ms)

  # On the node itself, since the runtime traces its own node only.
  defp on_nodes(names, module, function, args, timeout) do
    connected = [node() | Node.list()]
    nodes = if names == ["all"], do: connected, else: Enum.filter(connected, &("#{&1}" in names))
    gone = (names -- ["all"]) -- Enum.map(nodes, &to_string/1)

    {answers, errors} =
      nodes
      |> :erpc.multicall(module, function, args, timeout)
      |> Enum.zip_with(nodes, fn answer, node -> {to_string(node), answer} end)
      |> Enum.split_with(&match?({_node, {:ok, _answer}}, &1))

    {for({node, {:ok, answer}} <- answers, do: {node, answer}),
     for({node, error} <- errors, do: %{node: node, error: reason(error)}) ++
       for(node <- gone, do: %{node: node, error: "not connected"})}
  end

  defp reason({:error, {:erpc, reason}}), do: to_string(reason)
  defp reason(_crash), do: "couldn't trace"

  ## Rendering

  @doc "Whether a trace runs, for the page's header."
  def running(%{rows: []}, _selected), do: nil

  def running(%{rows: rows}, selected) do
    case for(%{running: true, node: node} <- rows, do: node) do
      [] -> "No trace running"
      nodes when selected == "all" -> "A trace is running on #{Enum.join(nodes, ", ")}"
      _this_one -> "A trace is running"
    end
  end

  @doc "What turns tracing on, for the sidebar and the pages."
  def how_to_add,
    do:
      "A trace costs a running node some work. Set tracing: true on runtime_dashboard to allow it."

  @doc "The form that starts a trace, or what allows it."
  attr :id, :string, required: true, doc: "the page's own id"
  attr :tracing, :boolean, required: true
  attr :form, :map, required: true
  attr :label, :string, required: true, doc: "of the target"
  attr :trace, AsyncResult, required: true
  attr :runtime_opts, :list, required: true
  attr :start, :any, required: true, doc: "the button's text, a function of how long it takes"
  attr :busy, :string, required: true, doc: "the button's text while it traces"
  attr :myself, :any, required: true
  slot :inner_block, doc: "what comes before the target"
  slot :after_target

  def trace_form(%{tracing: false} = assigns) do
    ~H"""
    <p>{how_to_add()}</p>
    """
  end

  def trace_form(assigns) do
    ~H"""
    <form
      id={"#{@id}-start"}
      class="start"
      phx-change="change_target"
      phx-submit="start_trace"
      phx-target={@myself}
    >
      {render_slot(@inner_block)}
      <.target_input label={@label} name="target" form={@form} />
      {render_slot(@after_target)}
      <button type="submit" disabled={!!@trace.loading}>
        {if @trace.loading, do: @busy, else: @start.(format_duration(window_ms(@runtime_opts)))}
      </button>
    </form>
    """
  end

  @doc "A field for a module, or for a process."
  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :form, :map, required: true

  def target_input(assigns) do
    ~H"""
    <label>
      {@label}
      <input
        type="text"
        name={@name}
        value={@form[@name]}
        placeholder={if @label == "Module", do: "MyApp.Billing", else: "MyApp.Cache or <0.123.0>"}
        autocomplete="off"
        autocapitalize="off"
        spellcheck="false"
        phx-debounce="300"
      />
    </label>
    """
  end

  @doc "What the last trace found, unless another node is picked since, and why it couldn't."
  attr :trace, AsyncResult, required: true
  attr :problem, :string, required: true
  attr :selected, :string, required: true
  slot :inner_block, required: true

  def outcome(assigns) do
    ~H"""
    <p :if={@problem} role="alert">{@problem}</p>
    <p :if={@trace.failed} role="alert">The trace failed.</p>
    <%= if @trace.ok? and @trace.result.selected == @selected do %>
      <p :for={error <- @trace.result.errors} role="alert">
        {if @selected == "all", do: "#{error.node}: "}{sentence(error.error)}
      </p>
      <ul :if={notes(@trace.result) != []} class="notes">
        <li :for={note <- notes(@trace.result)}>{note}</li>
      </ul>
      {render_slot(@inner_block, @trace.result)}
    <% end %>
    """
  end

  defp sentence("timeout"), do: "It timed out."
  defp sentence(error) when error in ["noconnection", "not connected"], do: "It isn't connected."

  defp sentence("couldn't trace"),
    do: "It couldn't trace. Does it run this version of phantom_mcp?"

  defp sentence(error), do: error

  defp notes(trace), do: trace.results |> Enum.flat_map(& &1.notes) |> Enum.uniq()

  @doc "How long a trace took and when it started, for its heading."
  def span(trace) do
    "#{format_duration(trace.window_ms)} from #{Calendar.strftime(trace.started_at, "%H:%M:%S")} UTC"
  end
end
