defmodule Phantom.Tools.RuntimeBroadwayDistributedTest do
  use Phantom.Test.NodeCase

  alias Phantom.Test.BroadwayPipeline
  alias Phantom.Tools.Runtime

  @node1 "node1@127.0.0.1"
  @pipeline Phantom.Tools.RuntimeBroadwayDistributedTest.Pipeline

  test "lists the pipelines of each node picked" do
    options = BroadwayPipeline.options(@pipeline)
    start_supervised!({BroadwayPipeline, options})
    held = :erpc.call(String.to_atom(@node1), BroadwayPipeline, :start_held, [options])
    on_exit(fn -> BroadwayPipeline.stop_held(held) end)

    read = fn nodes ->
      {:ok, result} =
        Runtime.broadway(%{"pipeline" => inspect(@pipeline), "nodes" => nodes}, [])

      assert result.errors == []
      result.rows |> Enum.map(&{&1.node, &1.process_count}) |> Enum.sort()
    end

    here = to_string(node())
    assert read.(["all"]) == Enum.sort([{here, 9}, {@node1, 9}])
    assert read.([@node1]) == [{@node1, 9}]
    assert read.([here]) == [{here, 9}]
  end
end
