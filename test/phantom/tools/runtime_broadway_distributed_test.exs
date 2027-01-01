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

    here = to_string(node())

    read = fn nodes ->
      {:ok, result} =
        Runtime.broadway(%{"pipeline" => inspect(@pipeline), "nodes" => nodes}, [])

      # All nodes include those that other tests start and stop meanwhile.
      assert Enum.filter(result.errors, &(&1.node in [here, @node1])) == []
      result.rows |> Enum.map(&{&1.node, &1.process_count}) |> Enum.sort()
    end

    assert read.(["all"]) == Enum.sort([{here, 9}, {@node1, 9}])
    assert read.([@node1]) == [{@node1, 9}]
    assert read.([here]) == [{here, 9}]
  end

  # Broadway keeps the name of a pipeline that stopped, and this one's now runs elsewhere.
  test "a pipeline that moved is listed where it runs, and hides none where it ran" do
    base = Module.concat(@pipeline, Moved)
    moved = {:via, :global, {base, "moved"}}
    stays = Module.concat(base, Stays)
    start_supervised!({BroadwayPipeline, BroadwayPipeline.options(stays)})
    start_supervised!({BroadwayPipeline, BroadwayPipeline.options(moved)})
    stop_supervised!(moved)

    node1 = String.to_atom(@node1)
    options = BroadwayPipeline.options(moved)
    held = :erpc.call(node1, BroadwayPipeline, :start_held, [options])
    on_exit(fn -> BroadwayPipeline.stop_held(held) end)
    assert moved |> GenServer.whereis() |> node() == node1

    read = fn node ->
      {:ok, result} = Runtime.broadway(%{"pipeline" => inspect(base), "nodes" => [node]}, [])
      assert result.errors == []
      Enum.map(result.rows, &{&1.pipeline, &1.process_count})
    end

    assert read.(to_string(node())) == [{inspect(stays), 9}]
    assert read.(@node1) == [{inspect(moved), 9}]
  end
end
