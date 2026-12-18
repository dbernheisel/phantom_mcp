defmodule Phantom.Tools.RuntimeDistributedTest do
  use Phantom.Test.NodeCase

  defmodule Router do
    use Phantom.Router, name: "RuntimeDistributed", vsn: "1.0"

    tool :runtime_memory, Phantom.Tools.Runtime
    tool :runtime_processes, Phantom.Tools.Runtime
  end

  defmodule Impatient do
    defdelegate __phantom_tool__(function), to: Phantom.Tools.Runtime

    def runtime_memory(args, session),
      do: Phantom.Tools.Runtime.runtime_memory(args, session, timeout: 0)
  end

  defmodule ImpatientRouter do
    use Phantom.Router, name: "RuntimeImpatient", vsn: "1.0"

    tool :runtime_memory, Phantom.Tools.RuntimeDistributedTest.Impatient
  end

  import Phantom.Test

  @node1 "node1@127.0.0.1"
  @node2 "node2@127.0.0.1"

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: ImpatientRouter)
    :ok
  end

  test "collects from every connected node" do
    assert %{structuredContent: %{rows: rows, errors: []}} =
             Router |> build_session() |> call_tool(:runtime_memory, %{nodes: ["all"]})

    nodes = rows |> Enum.map(& &1.node) |> Enum.sort()
    assert nodes == Enum.sort([to_string(node()), @node1, @node2])
  end

  test "collects from the named nodes only" do
    assert %{structuredContent: %{rows: rows}} =
             Router
             |> build_session()
             |> call_tool(:runtime_processes, %{nodes: [@node1], limit: 3})

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.node == @node1))
  end

  test "a node that doesn't answer in time is a per-node error, not a failed call" do
    assert %{structuredContent: %{errors: errors}} =
             ImpatientRouter
             |> build_session()
             |> call_tool(:runtime_memory, %{nodes: [@node1, @node2]})

    assert [%{node: @node1, error: "timeout"}, %{node: @node2, error: "timeout"}] =
             Enum.sort_by(errors, & &1.node)
  end
end
