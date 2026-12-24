defmodule Phantom.Dashboard.RegistryReader do
  @moduledoc false
  # Reads what each MCP router has now for the Registry page, and how often each of those
  # was called.
  #
  # The tools, prompts and resources are from `Phantom.Cache`, which each node has a list
  # of its own in, and their calls from its history.

  import Phantom.Dashboard.HistoryReader, only: [cut: 1, given: 1]

  alias Phantom.Cache
  alias Phantom.Dashboard.HistoryReader

  @kinds [:tools, :prompts, :resources]

  @methods %{"tools/call" => :tools, "prompts/get" => :prompts, "resources/read" => :resources}

  # A client can call any name.
  @not_here_limit 20

  @doc """
  The routers of the node picked, or of every one for `"all"`, and of each kind its
  `items` by router and name, and the calls of names that none of them has: `not_here`.
  """
  def read(%{"nodes" => [picked]}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    nodes = nodes_by_router(answers)

    calls =
      answers
      |> Enum.flat_map(fn {_node, answer} -> answer.calls end)
      |> Enum.group_by(& &1.id)
      |> Map.new(fn {id, same} -> {id, Enum.reduce(same, &add_calls/2)} end)

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       histories: HistoryReader.histories(answers),
       routers: nodes |> Map.keys() |> Enum.sort(),
       not_loaded: not_loaded(nodes, answers),
       kinds: Map.new(@kinds, &{&1, kind(&1, answers, nodes, calls)})
     }}
  end

  defp nodes_by_router(answers) do
    routers = for {node, answer} <- answers, router <- answer.routers, do: {router, node}
    Enum.group_by(routers, &elem(&1, 0), &elem(&1, 1))
  end

  # The nodes without a router that another has, by router.
  defp not_loaded(nodes, answers) do
    answered = Enum.map(answers, &elem(&1, 0))

    for {router, loaded} <- Enum.sort(nodes), missing = answered -- loaded, missing != [] do
      {router, missing}
    end
  end

  defp kind(kind, answers, nodes, calls) do
    items =
      for({node, answer} <- answers, %{kind: ^kind} = item <- answer.items, do: {item, node})
      |> Enum.group_by(fn {item, _node} -> {item.router, item.name} end)
      |> Enum.sort()
      |> Enum.map(fn {{router, _name}, [{item, _node} | _] = same} ->
        on = same |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        item
        |> Map.merge(%{on: on, missing_on: nodes[router] -- on})
        |> Map.merge(Map.get(calls, item.id, %{calls: 0, last_at: nil}) |> counted())
      end)

    ids = MapSet.new(items, & &1.id)

    not_here =
      calls
      |> Map.values()
      |> Enum.filter(&(&1.kind == kind and &1.id not in ids))
      |> Enum.sort_by(&{-&1.last_at, &1.name})

    %{
      items: items,
      partial: Enum.count(items, &(&1.missing_on != [])),
      # The history doesn't have the router that a call was for.
      shared?: MapSet.size(ids) < length(items),
      not_here: Enum.take(not_here, @not_here_limit),
      not_here_total: length(not_here)
    }
  end

  defp counted(calls), do: Map.take(calls, [:calls, :last_at])

  defp add_calls(one, other),
    do: %{one | calls: one.calls + other.calls, last_at: max(one.last_at, other.last_at)}

  ## On each node

  @doc false
  def on_node do
    %{calls: calls, history: history} = HistoryReader.on_node()
    routers = Cache.routers()

    %{
      routers: Enum.map(routers, &inspect/1),
      items: Enum.flat_map(routers, &items/1),
      calls: calls(calls),
      history: history
    }
  end

  defp items(router) do
    compiled = router.__phantom__(:info)

    for {kind, type} <- [tools: :tools, prompts: :prompts, resources: :resource_templates],
        by_router = MapSet.new(compiled[type], & &1.name),
        spec <- Cache.list(nil, router, type) do
      name = called_as(spec)

      %{
        id: id(kind, name),
        kind: kind,
        router: inspect(router),
        name: name,
        by_router?: spec.name in by_router,
        redacts: redacts(spec)
      }
    end
  end

  # What the history has as the name of its calls.
  defp called_as(%Phantom.ResourceTemplate{uri_template: uri_template}), do: uri_template
  defp called_as(%{name: name}), do: name

  defp redacts(%Phantom.Tool{input_schema: %{redacted: redacted}}),
    do: redacted |> fields() |> Enum.sort()

  # Only a tool's fields can be.
  defp redacts(_spec), do: []

  # Each field is there by its name as an atom too.
  defp fields(redacted) do
    for {name, inner} <- redacted, is_binary(name), field <- field(name, inner), do: field
  end

  defp field(name, :mask), do: [name]
  defp field(name, {:each, inner}), do: field(name <> "[]", inner)
  defp field(name, inner), do: Enum.map(fields(inner), &"#{name}.#{&1}")

  defp calls(calls) do
    calls
    |> Enum.group_by(&{@methods[&1.method], given(&1[:name])})
    |> Enum.map(fn {{kind, name}, [last | _] = calls} ->
      %{id: id(kind, name), kind: kind, name: cut(name), calls: length(calls), last_at: last.at}
    end)
  end

  # In place of the whole name, which can be megabytes.
  defp id(kind, name), do: :crypto.hash(:sha256, :erlang.term_to_binary({kind, name}))
end
