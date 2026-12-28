defmodule Phantom.Dashboard.CallTreeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phantom.Dashboard.CallTree

  # A call as `Phantom.Tools.Runtime.trace/2` has it.
  defp call(id, caller, function, started_ns, time_ns) do
    %{
      id: id,
      caller: caller,
      process: "#PID<0.1.0>",
      function: function,
      started_ns: started_ns,
      time_ns: time_ns
    }
  end

  defp nested do
    [
      call(0, nil, "run/1", 0, 40_000_000),
      call(1, 0, "quote/1", 0, 10_000_000),
      call(4, 0, "charge/1", 10_000_000, 30_000_000)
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
               %{time_ns: nil, width: nil},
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
            call(7, nil, "run/1", 50_000_000, 40_000_000),
            call(8, 7, "quote/1", 50_000_000, 20_000_000),
            call(9, nil, "quote/1", 95_000_000, 20_000_000)
          ]

      assert [
               %{function: "run/1", calls: 2, time_ns: 80_000_000, width: 80.0},
               %{
                 function: "quote/1",
                 caller: "run/1",
                 calls: 2,
                 time_ns: 30_000_000,
                 width: 30.0
               },
               %{function: "charge/1", calls: 1, time_ns: 30_000_000, width: 30.0},
               %{function: "quote/1", caller: nil, calls: 1, time_ns: 20_000_000, x: 80.0}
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
                 %{function: "export/1", time_ns: 0, finished?: false, width: 100.0},
                 %{function: "fetch/1", time_ns: 5, finished?: true, width: 100.0}
               ],
               unfinished: 1,
               too_short: 0
             } = CallTree.flame(calls)
    end

    test "keeps the calls of a function that finished apart from those that didn't" do
      calls = [
        call(0, nil, "go/1", 0, 10),
        call(1, 0, "charge/1", 0, 10),
        call(2, nil, "go/1", 10, nil),
        call(3, 2, "charge/1", 10, 90)
      ]

      assert [
               %{function: "go/1", finished?: true, time_ns: 10, x: +0.0, width: 10.0},
               %{function: "charge/1", time_ns: 10, x: +0.0, width: 10.0},
               %{function: "go/1", finished?: false, calls: 1, x: 10.0, width: 90.0},
               %{function: "charge/1", time_ns: 90, x: 10.0, width: 90.0}
             ] = CallTree.flame(calls).bars |> Enum.sort_by(&{&1.x, &1.depth})
    end

    test "adds up calls that are each shorter than a microsecond" do
      short = for id <- 1..200, do: call(id, 0, "short/1", id * 1_000, 100)

      assert %{bars: bars, too_short: 0} =
               CallTree.flame([call(0, nil, "run/1", 0, 1_000_000) | short])

      assert [_run, %{function: "short/1", calls: 200, time_ns: 20_000, width: 2.0}] = bars
    end

    test "keeps a call inside its caller when their times can't both be right" do
      calls = [call(0, nil, "walk/1", 0, 10), call(1, 0, "walk/1", 0, 40)]
      assert [%{width: 100.0, time_ns: 10}, %{width: 100.0}] = CallTree.flame(calls).bars
    end

    test "has the widest bars first, each after its caller's" do
      calls = for id <- 0..4_999, do: call(id, if(id > 0, do: id - 1), "down/1", id, 5_000)
      assert %{bars: bars} = CallTree.flame(calls)
      assert Enum.map(bars, & &1.depth) == Enum.to_list(0..4_999)
    end

    test "counts the finished calls that are too short for a bar" do
      calls = [
        call(0, nil, "run/1", 0, 5_000_000_000),
        call(1, 0, "fast/0", 0, 0),
        call(2, 0, "short/0", 9, 90)
      ]

      assert %{bars: [%{function: "run/1"}], unfinished: 0, too_short: 2} = CallTree.flame(calls)
      assert %{bars: [], too_short: 1} = CallTree.flame([call(0, nil, "fast/0", 0, 0)])
      assert %{bars: [], unfinished: 0, too_short: 0} = CallTree.flame([])
    end
  end

  describe "flame_graph/1" do
    defp draw(calls, module \\ "MyApp") do
      (&CallTree.flame_graph/1)
      |> render_component(calls: calls, module: module, shown: 100)
      |> LazyHTML.from_fragment()
    end

    defp texts(html, selector), do: html |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.text/1)

    test "dashes only the bars of calls that didn't finish" do
      # A trace mostly ends during a call.
      cut_off = [
        call(5, nil, "run/1", 50_000_000, nil),
        call(6, 5, "quote/1", 50_000_000, 10_000_000)
      ]

      html = draw(nested() ++ cut_off)
      assert texts(html, ".untimed text") == ["run/1"]
      assert texts(html, ".untimed title") == ["run/1: 1 call, not finished"]
      assert "run/1 · 40 ms" in texts(html, "svg:not(.untimed) > text")
      assert "run/1: 1 call, 40 ms in all" in texts(html, "svg:not(.untimed) > title")
    end

    test "says which calls have no bar" do
      calls = [
        call(0, nil, "run/1", 0, 5_000_000_000),
        call(1, 0, "fast/0", 0, 0),
        call(2, 0, "fast/0", 9, 90),
        call(3, nil, "wait/0", 9, nil)
      ]

      text = calls |> draw() |> LazyHTML.text()
      assert text =~ "2 calls too short to draw have no bar."
      assert text =~ "1 call that did not finish has no bar."
      refute draw(nested()) |> LazyHTML.text() =~ "no bar"
    end

    test "leaves out the module, however its name was typed" do
      for {typed, function} <- [
            {"MyApp", "MyApp.run/1"},
            {"Elixir.MyApp", "MyApp.run/1"},
            {":string", ":string.run/1"},
            {"string", ":string.run/1"},
            {"my-app", ~s(:"my-app".run/1)}
          ] do
        assert [call(0, nil, function, 0, 1_000)] |> draw(typed) |> texts("svg text") == [
                 "run/1 · 1 µs"
               ]
      end
    end
  end
end
