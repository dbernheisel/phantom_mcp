defmodule Phantom.Dashboard.PortDetail do
  @moduledoc false
  # One port or socket on the Ports page, as `PortReader.on_each_node/2` has it, with a
  # column for each node.
  use Phoenix.Component

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.ProcessReader

  attr :port, :string, required: true, doc: "what it was opened by"
  attr :result, :map, required: true
  attr :base_path, :string, required: true, doc: "where the dashboard is, or nil outside it"

  def port_detail(assigns) do
    assigns = assign(assigns, columns: columns(assigns.result))

    ~H"""
    <div class="scroll">
      <table class="matrix">
        <thead>
          <tr>
            <td></td>
            <th :for={{node, _row} <- @columns} scope="col"><code>{node}</code></th>
          </tr>
        </thead>
        <tbody>
          <tr>
            <th scope="row">State</th>
            <td :for={{node, row} <- @columns} class={!row && "mute"}>{state(row, node, @result)}</td>
          </tr>
          <.facts facts={about()} columns={@columns} base_path={@base_path} />
        </tbody>
        <tbody :for={{title, key, facts} <- shown_groups(@result.rows)}>
          <tr>
            <th scope="rowgroup">{title}</th>
            <td :for={{_node, row} <- @columns} class="mute">
              {if unanswered?(row, key), do: "Its owner didn't answer"}
            </td>
          </tr>
          <.facts facts={facts} columns={@columns} base_path={@base_path} />
        </tbody>
      </table>
    </div>
    <p :if={@result.rows == [] and @result.absent != []}>
      {@port} isn't open on {Enum.join(@result.absent, ", ")}. It may have closed since it was listed.
    </p>
    """
  end

  attr :facts, :list, required: true
  attr :columns, :list, required: true
  attr :base_path, :string, required: true

  # Without those that none of the nodes has.
  defp facts(assigns) do
    ~H"""
    <tr :for={{heading, value} <- @facts} :if={Enum.any?(@columns, &has?(&1, value))}>
      <th scope="row">{heading}</th>
      <td :for={{_node, row} <- @columns}>
        <.fact :if={row} value={value.(row)} node={row.node} base_path={@base_path} />
      </td>
    </tr>
    """
  end

  defp has?({_node, nil}, _value), do: false
  defp has?({_node, row}, value), do: value.(row) != nil

  defp fact(%{value: {:processes, []}} = assigns), do: ~H"None"

  defp fact(%{value: {:processes, _processes}} = assigns) do
    ~H"""
    <%= for {{pid, name}, index} <- Enum.with_index(elem(@value, 1)) do %>
      {if index > 0, do: ", "}<.process_link
        pid={pid}
        name={name}
        node={@node}
        base_path={@base_path}
      />
    <% end %>
    """
  end

  defp fact(%{value: {:code, _text}} = assigns), do: ~H"<code>{elem(@value, 1)}</code>"
  defp fact(assigns), do: ~H"{@value}"

  defp columns(result),
    do: for(node <- result.nodes, do: {node, Enum.find(result.rows, &(&1.node == node))})

  defp state(nil, node, result) do
    case Enum.find(result.errors, &(&1.node == node)) do
      %{error: error} -> unread(error)
      nil -> "Not open here"
    end
  end

  # A program's port has no state of its own.
  defp state(row, _node, _result), do: port_state(row.state) || "open"

  defp unanswered?(nil, _key), do: false
  defp unanswered?(row, key), do: to_string(key) in row.unanswered

  defp shown_groups(rows) do
    Enum.filter(groups(), fn {_title, key, facts} ->
      Enum.any?(rows, fn row ->
        unanswered?(row, key) or Enum.any?(facts, fn {_heading, value} -> value.(row) != nil end)
      end)
    end)
  end

  ## What's known of it

  defp about do
    [
      {"Name", &{:code, &1.name}},
      {"Type", &port_type/1},
      {"Local address", & &1.local_address},
      {"Peer address", & &1.peer_address},
      {"Owner", &{:processes, [{ProcessReader.local_pid(&1.owner), &1.owner_name}]}}
    ]
  end

  # Each with its key in the row, and in `unanswered`.
  defp groups do
    [
      {"Traffic", :traffic,
       [
         {"Received", &amount(&1.traffic, :received_bytes, :received_packets)},
         {"Largest and average received",
          &sizes(&1.traffic, :largest_received, :average_received)},
         {"Sent", &amount(&1.traffic, :sent_bytes, :sent_packets)},
         {"Largest and average sent", &sizes(&1.traffic, :largest_sent, :average_sent)},
         {"Waiting to be sent", &bytes(&1.traffic[:pending_bytes])}
       ]},
      {"Socket options", :options,
       [
         {"Buffers", &buffers(&1.options)},
         {"Active", &option(&1.options, :active)},
         {"No delay", &option(&1.options, :nodelay)},
         {"Keepalive", &option(&1.options, :keepalive)},
         {"Packet", &option(&1.options, :packet)}
       ]},
      {"Port", :port,
       [
         {"ID", &(&1.id && to_string(&1.id))},
         {"Registered name", &(&1.registered_name && {:code, &1.registered_name})},
         {"Memory", &bytes(&1.memory)},
         {"OS pid", &(&1.os_pid && to_string(&1.os_pid))},
         {"Links", &processes(&1.links)},
         {"Monitors", &processes(&1.monitors)},
         {"Monitored by", &processes(&1.monitored_by)}
       ]},
      {"TLS", :tls,
       [
         {"Protocol", &(&1.tls && &1.tls.protocol)},
         {"Cipher", &(&1.tls && {:code, &1.tls.cipher})},
         {"Peer certificate", &(&1.tls && certificate(&1.tls.peer_subject))}
       ]}
    ]
  end

  defp certificate(nil), do: "None"
  defp certificate(""), do: "A certificate, with no subject to show"
  defp certificate(subject), do: subject

  # Only a socket counts packets.
  defp amount(traffic, bytes, packets) do
    case traffic do
      %{^bytes => sent, ^packets => count} ->
        "#{format_bytes(sent)} in #{count(count, "packet", "packets")}"

      %{^bytes => sent} ->
        format_bytes(sent)
    end
  end

  defp sizes(traffic, largest, average) do
    with %{^largest => largest, ^average => average} <- traffic,
         do: "#{format_bytes(largest)}, #{format_bytes(average)}",
         else: (_ -> nil)
  end

  defp bytes(nil), do: nil
  defp bytes(bytes), do: format_bytes(bytes)

  defp buffers(nil), do: nil

  defp buffers(options) do
    for {key, name} <- [recbuf: "receive", sndbuf: "send", buffer: "user"],
        size = options[key] do
      "#{name} #{format_bytes(size)}"
    end
    |> Enum.join(", ")
  end

  # `false` is a value.
  defp option(nil, _key), do: nil

  defp option(options, key) do
    with {:ok, value} <- Map.fetch(options, key), do: to_string(value), else: (:error -> nil)
  end

  defp processes(nil), do: nil
  defp processes(pids), do: {:processes, Enum.map(pids, &{&1, &1})}
end
