defmodule Phantom.Dashboard.ETSDetail do
  @moduledoc false
  # One ETS table on the Tables page, as `ETSReader.on_each_node/2` has it, with a column for
  # each node.
  use Phoenix.Component

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.ETSReader

  attr :table, :string, required: true, doc: "what it was opened by"
  attr :result, :map, required: true
  attr :base_path, :string, required: true, doc: "where the dashboard is, or nil outside it"

  def ets_detail(assigns) do
    assigns =
      assign(assigns,
        columns: columns(assigns.result),
        facts: facts(assigns.result),
        around: around()
      )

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
          <tr :for={{heading, value} <- @facts} :if={@result.rows != []}>
            <th scope="row">{heading}</th>
            <td :for={{_node, row} <- @columns}>{row && value.(row)}</td>
          </tr>
        </tbody>
        <tbody :if={@result.rows != []}>
          <tr>
            <th scope="rowgroup">Processes</th>
            <td :for={_column <- @columns}></td>
          </tr>
          <tr :for={{heading, relation} <- @around}>
            <th scope="row">{heading}</th>
            <td :for={{_node, row} <- @columns}>
              <.members :if={row} row={row} relation={relation} base_path={@base_path} />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <p :if={@result.rows == [] and @result.absent != []}>
      {@table} isn't on {Enum.join(@result.absent, ", ")}. It may have been deleted since it was listed.
    </p>
    """
  end

  defp members(%{row: row, relation: relation} = assigns) do
    assigns =
      assign(assigns,
        members: Enum.filter(row.members, &(relation in &1.relations)),
        more: Map.get(row.more, relation, 0)
      )

    ~H"""
    <span :if={@members == [] and @more == 0} class="mute">None</span>
    <span phx-no-format><%= for {member, index} <- Enum.with_index(@members) do %>{if index > 0, do: ", "}<.member_link member={member} base_path={@base_path} /><% end %>{if @more > 0, do: " and #{format_number(@more)} more"}</span>
    """
  end

  defp columns(result),
    do: for(node <- result.nodes, do: {node, Enum.find(result.rows, &(&1.node == node))})

  defp state(nil, node, result) do
    case Enum.find(result.errors, &(&1.node == node)) do
      %{error: error} -> unread(error)
      nil -> "Not here"
    end
  end

  defp state(_row, _node, _result), do: "Here"

  defp facts(result) do
    kept_by_mnesia = [{"Mnesia table", &ETSReader.storage(&1[:mnesia_storage])}]

    [
      {"Name", &code(&1.name)},
      {"ID", &code(&1.id)},
      {"Type", & &1.type},
      {"Protection", & &1.protection},
      {"Size", &format_number(&1.size)},
      {"Memory", &format_bytes(&1.memory)}
      | if(Enum.any?(result.rows, & &1[:mnesia_storage]), do: kept_by_mnesia, else: [])
    ]
  end

  defp around do
    [
      {"Owner", :owner},
      {"Heir", :heir},
      {"Fixed by", :fixed_by},
      {"Linked to its owner", :owner_links}
    ]
  end

  defp code(text) do
    assigns = %{text: text}
    ~H"<code>{@text}</code>"
  end
end
