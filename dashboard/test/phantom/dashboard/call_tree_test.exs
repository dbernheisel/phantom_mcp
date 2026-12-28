defmodule Phantom.Dashboard.CallTreeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phantom.Dashboard.CallTree

  # A call as `Phantom.Tools.Runtime.trace/2` has it.
  defp call(id, caller, function, started_us, time_us) do
    %{
      id: id,
      caller: caller,
      process: "#PID<0.1.0>",
      function: function,
      started_us: started_us,
      time_us: time_us
    }
  end

  defp nested do
    [
      call(0, nil, "run/1", 0, 40_000),
      call(1, 0, "quote/1", 0, 10_000),
      call(4, 0, "charge/1", 10_000, 30_000)
    ]
  end

  describe "sequence/1" do
    test "has each call below its caller, in order, and when it ran" do
      assert [
               %{function: "run/1", caller: nil, depth: 0, x: +0.0, width: 100.0},
               %{function: "quote/1", caller: "run/1", depth: 1, x: +0.0, width: 25.0},
               %{function: "charge/1", caller: "run/1", depth: 1, x: 25.0, width: 75.0}
             ] = CallTree.sequence(nested())
    end

    test "keeps the calls of processes that ran at the same time apart" do
      calls = [
        call(0, nil, "a/0", 0, 10),
        call(1, nil, "b/0", 1, 10),
        call(2, 0, "in_a/0", 2, 1),
        call(3, 1, "in_b/0", 3, 1)
      ]

      assert ["a/0", "in_a/0", "b/0", "in_b/0"] =
               calls |> CallTree.sequence() |> Enum.map(& &1.function)
    end

    test "gives a call without a time none, and its callees the scale of what's known" do
      calls = [
        call(0, nil, "export/1", 0, nil),
        call(1, 0, "fetch/1", 0, 5),
        call(2, 0, "fetch/1", 5, 15)
      ]

      assert [
               %{time_us: nil, width: nil},
               %{x: +0.0, width: 25.0},
               %{x: 25.0, width: 75.0}
             ] = CallTree.sequence(calls)
    end

    test "shows a call that's too short to draw" do
      calls = [call(0, nil, "run/1", 0, 1_000_000), call(1, 0, "last/1", 1_000_000, 0)]
      assert [_run, %{x: 99.5, width: 0.5}] = CallTree.sequence(calls)
      assert [%{x: +0.0, width: 100.0}] = CallTree.sequence([call(0, nil, "fast/0", 7, 0)])
    end
  end

  describe "flame/1" do
    test "has a bar for each function, as wide as its time and inside its caller's" do
      assert %{
               bars: [
                 %{function: "run/1", caller: nil, depth: 0, x: +0.0, width: 100.0},
                 %{function: "charge/1", caller: "run/1", depth: 1, x: 25.0, width: charge},
                 %{function: "quote/1", caller: "run/1", depth: 1, x: +0.0, width: quoted}
               ]
             } = CallTree.flame(nested())

      # 30 ms and 10 ms.
      assert charge / quoted == 3.0
    end

    test "adds up the calls with the same callers, and not those with others" do
      calls =
        nested() ++
          [
            call(7, nil, "run/1", 50_000, 40_000),
            call(8, 7, "quote/1", 50_000, 20_000),
            call(9, nil, "quote/1", 95_000, 20_000)
          ]

      assert [
               %{function: "run/1", calls: 2, time_us: 80_000, width: 80.0},
               %{function: "quote/1", caller: "run/1", calls: 2, time_us: 30_000, width: 30.0},
               %{function: "charge/1", calls: 1, time_us: 30_000, width: 30.0},
               %{function: "quote/1", caller: nil, calls: 1, time_us: 20_000, x: 80.0}
             ] = CallTree.flame(calls).bars |> Enum.sort_by(&{&1.x, &1.depth})
    end

    test "starts a bar where its caller's does, or where the one beside it ends" do
      calls = [
        call(0, nil, "first/0", 0, 20),
        call(1, nil, "second/0", 20, 80),
        call(2, 1, "one/0", 20, 30),
        call(3, 1, "two/0", 50, 40)
      ]

      assert %{"first/0" => +0.0, "second/0" => 20.0, "one/0" => 20.0, "two/0" => 50.0} =
               Map.new(CallTree.flame(calls).bars, &{&1.function, &1.x})
    end

    test "has no time for calls that didn't finish: their bar is what's known below them" do
      calls = [
        call(0, nil, "export/1", 0, nil),
        call(1, 0, "fetch/1", 0, 5),
        call(2, nil, "wait/0", 9, nil)
      ]

      assert %{
               bars: [
                 %{function: "export/1", time_us: 0, unfinished: 1, width: 100.0},
                 %{function: "fetch/1", time_us: 5, unfinished: 0, width: 100.0}
               ],
               unfinished: 1
             } = CallTree.flame(calls)
    end

    test "keeps a call inside its caller when their times can't both be right" do
      calls = [call(0, nil, "walk/1", 0, 10), call(1, 0, "walk/1", 0, 40)]
      assert [%{width: 100.0, time_us: 10}, %{width: 100.0}] = CallTree.flame(calls).bars
    end

    test "has the widest bars first, each after its caller's" do
      calls = for id <- 0..4_999, do: call(id, if(id > 0, do: id - 1), "down/1", id, 5_000)
      assert %{bars: bars} = CallTree.flame(calls)
      assert Enum.map(bars, & &1.depth) == Enum.to_list(0..4_999)
    end

    test "is empty when no call took any time" do
      assert %{bars: [], unfinished: 0} = CallTree.flame([call(0, nil, "fast/0", 0, 0)])
      assert %{bars: [], unfinished: 0} = CallTree.flame([])
    end
  end

  describe "flame_graph/1" do
    defp untimed(calls) do
      (&CallTree.flame_graph/1)
      |> render_component(calls: calls, module: "MyApp", shown: 100)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".untimed text")
      |> Enum.map(&LazyHTML.text/1)
    end

    test "dashes the bar of a function whose calls all didn't finish, not of one with a time" do
      # A trace mostly ends during a call.
      cut_off = [call(5, nil, "run/1", 50_000, nil), call(6, 5, "quote/1", 50_000, 10_000)]
      assert untimed(nested() ++ cut_off) == []
      assert untimed(cut_off) == ["run/1"]
    end
  end
end
