defmodule Phantom.Dashboard.BroadwayTest do
  # Not async: the page lists every pipeline on the node, one test unloads Broadway, and one
  # starts a node, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.BroadwayPipeline
  alias Phantom.DashboardTest.Library
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.Tools.Runtime.BroadwayBuffer

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @marker "m4rk3r-in-a-message"

  @pipelines "table[id$=-pipelines]"
  @stages "table[id$=-stages]"

  defp open(path \\ "/runtime/broadway") do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp start_pipeline(name, opts \\ []),
    do: start_supervised!({BroadwayPipeline, [name: name] ++ opts})

  # Sends each message on its own, and waits until the pipeline acked them all.
  defp send_messages(pipeline, messages) do
    for data <- messages do
      ref = Broadway.test_message(pipeline, data, metadata: %{note: @marker})
      assert_receive {:ack, ^ref, _successful, _failed}, 2_000
    end
  end

  # A stage's last event comes after the ack.
  defp await_counted(pipeline, failed) do
    eventually(fn ->
      {:ok, %{stages: stages}} = BroadwayBuffer.read(BroadwayBuffer)

      failed == Enum.sum(for {{^pipeline, _kind, _key}, stage} <- stages, do: stage.failed)
    end)
  end

  defp eventually(fun, tries \\ 300) do
    cond do
      fun.() -> :ok
      tries > 0 -> receive after: (10 -> eventually(fun, tries - 1))
      true -> flunk("condition never held")
    end
  end

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    view
  end

  defp exactly(title), do: ~r/^\s*#{Regex.escape(title)}\s*$/

  defp cells(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  defp rows(view, table) do
    for tr <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#{table} tbody tr") do
      tr
      |> LazyHTML.query("td")
      |> Enum.map_join(" ", &LazyHTML.text(&1, separator: " "))
      |> String.split()
      |> Enum.join(" ")
    end
  end

  defp picked(view), do: cells(view, "#{@pipelines} button[aria-pressed=true]")

  describe "with a pipeline" do
    test "lists its stages in the order of its messages, with their processes and options" do
      start_pipeline(MyApp.Pipeline)
      view = open()

      assert has_element?(view, "header .meta", "1 pipeline")
      assert rows(view, @pipelines) == ["MyApp.Pipeline 9 0"]
      assert has_element?(view, "h2 code", "MyApp.Pipeline")
      assert has_element?(view, "p", "In the order that messages go through them.")

      assert rows(view, @stages) == [
               "Producers Broadway.DummyProducer 1 0",
               "Processors max demand 4 2 0",
               "Batcher default batch size 5, batch timeout 10 ms 1 0",
               "Batch processors default 3 0",
               "Batcher s3 batch size 2, batch timeout 20 ms 1 0",
               "Batch processors s3 1 0"
             ]
    end

    test "says which options are functions, and how a producer is limited" do
      start_pipeline(MyApp.Pipeline,
        partition_by: &:erlang.phash2(&1.data),
        producer: [
          module: {Broadway.DummyProducer, []},
          rate_limiting: [allowed_messages: 50, interval: 1_000]
        ],
        batchers: [
          default: [batch_size: {0, fn _message, acc -> {:emit, acc} end}, max_demand: 7]
        ]
      )

      assert cells(open(), "#{@stages} tbody td:nth-child(2)") == [
               "Broadway.DummyProducer, at most 50 messages in 1 s",
               "max demand 4, partitioned",
               "batch size from a function, batch timeout 1 s, max demand 7, partitioned",
               ""
             ]
    end

    test "marks the messages waiting" do
      start_pipeline(MyApp.Pipeline)
      busy = Process.whereis(MyApp.Pipeline.Broadway.Batcher_s3)
      :sys.suspend(busy)
      for _ <- 1..120, do: send(busy, :unknown)

      view = open()
      assert has_element?(view, "#{@pipelines} td .warn", "120")
      assert has_element?(view, "#{@stages} tr:nth-child(5) td .warn", "120")
      :sys.resume(busy)
    end

    test "without a buffer leaves out what only that knows, and says how to add it" do
      start_pipeline(MyApp.Pipeline)
      view = open()

      assert cells(view, "#{@pipelines} th") == ["Pipeline", "Processes", "Messages waiting"]

      assert cells(view, "#{@stages} th") ==
               ["Stage", "Options", "Processes", "Messages waiting"]

      refute has_element?(view, "header .meta", "the last 10 minutes")
      refute has_element?(view, ".notes")
      assert has_element?(view, "p", "add Phantom.Tools.Runtime.BroadwayBuffer to your superv")
    end
  end

  describe "with a buffer" do
    setup do
      start_supervised!(BroadwayBuffer)
      :ok
    end

    test "shows each stage's throughput, failures, times and how busy it is" do
      start_pipeline(MyApp.Pipeline)
      send_messages(MyApp.Pipeline, [:ok, :ok, :ok, {:fail, 1}, {:s3, 1}])
      await_counted(MyApp.Pipeline, 2)

      view = open()
      assert has_element?(view, "header .meta", "the last 10 minutes")
      assert [row] = rows(view, @pipelines)
      assert row =~ ~r/^MyApp.Pipeline 9 0 5\.0 2\.0 (Batch|Process)\D+, \S+%$/

      assert [producers, processors, batcher, batch_processors, s3, s3_processors] =
               rows(view, @stages)

      assert producers =~ ~r/^Producers Broadway.DummyProducer 1 0 – – – –$/
      assert processors =~ ~r/^Processors max demand 4 2 0 5\.0 1\.0 \S+ \S+ a message \S+%$/
      assert batcher =~ ~r/^Batcher default .* 1 0 3\.0 – – \S+%$/
      assert batch_processors =~ ~r/^Batch processors default 3 0 3\.0 0\.0 .* a batch \S+%$/
      assert s3 =~ ~r/^Batcher s3 .* 1 0 1\.0 – – \S+%$/
      assert s3_processors =~ ~r/^Batch processors s3 1 0 1\.0 1\.0 .* a batch \S+%$/

      # 1 of 4 failed, and all of them.
      assert has_element?(view, "#{@stages} tr:nth-child(2) td .hot", "1.0")
      assert has_element?(view, "#{@stages} tr:nth-child(6) td .hot", "1.0")
      refute has_element?(view, "#{@stages} tr:nth-child(4) td .hot")
      assert has_element?(view, "p", "Busy is the share of the time")
      refute has_element?(view, "p", "add Phantom.Tools.Runtime.BroadwayBuffer")
    end

    test "opens on the pipeline that fails most, and shows another when it's picked" do
      for name <- [MyApp.A, MyApp.B], do: start_pipeline(name)
      send_messages(MyApp.B, [{:fail, 1}])
      await_counted(MyApp.B, 1)

      view = open()
      assert cells(view, "#{@pipelines} tbody td:first-child") == ["MyApp.B", "MyApp.A"]
      assert picked(view) == ["MyApp.B"]
      assert has_element?(view, "h2", "MyApp.B")

      click(view, "#{@pipelines} td button", "MyApp.A")
      assert picked(view) == ["MyApp.A"]
      assert has_element?(view, "h2", "MyApp.A")

      # A sort doesn't open another one, and neither does Refresh.
      click(view, "#{@pipelines} th button", "Pipeline")
      click(view, "header button", "Refresh")
      render_async(view, @timeout)
      assert picked(view) == ["MyApp.A"]
      assert cells(view, "#{@pipelines} tbody td:first-child") == ["MyApp.A", "MyApp.B"]
    end

    # As when its processors were done with a message over 10 minutes ago, or before the
    # buffer started, and its batch failed since.
    test "shows the failures of a pipeline that had no messages" do
      start_pipeline(MyApp.Pipeline)

      :telemetry.execute([:broadway, :batch_processor, :stop], %{duration: 1}, %{
        topology_name: MyApp.Pipeline,
        batch_info: %{batcher: :s3},
        successful_messages: [],
        failed_messages: [:message, :message]
      })

      view = open()
      assert [row] = rows(view, @pipelines)
      assert row =~ ~r/^MyApp.Pipeline 9 0 0\.0 2\.0 /
      assert has_element?(view, "#{@pipelines} td .hot", "2.0")
      assert has_element?(view, "#{@stages} tr:nth-child(6) td .hot", "2.0")
    end

    test "never shows a message or its metadata" do
      start_pipeline(MyApp.Pipeline, context: %{secret: @marker})
      send_messages(MyApp.Pipeline, [@marker, {:fail, @marker}, {:s3, @marker}])
      await_counted(MyApp.Pipeline, 2)

      view = open()
      assert has_element?(view, @stages)
      refute render(view) =~ @marker
      click(view, ".seg button", "Map")
      assert has_element?(view, "[data-source]")
      refute render(view) =~ @marker
    end

    test "draws the stages as a map, with those that fail marked" do
      start_pipeline(MyApp.Pipeline)
      send_messages(MyApp.Pipeline, List.duplicate(:ok, 10) ++ [{:fail, 1}, {:s3, 1}])
      await_counted(MyApp.Pipeline, 2)

      view = open()
      refute has_element?(view, "[phx-hook=RuntimeMap]")
      click(view, ".seg button", "Map")
      refute has_element?(view, @stages)
      assert has_element?(view, "[phx-hook=RuntimeMap][data-label*='MyApp.Pipeline']")

      [source] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-source]")
        |> LazyHTML.attribute("data-source")

      # 1 of 12 failed, and all of them.
      assert source =~ ~s(s0["Producers<br/>Broadway.DummyProducer<br/>1 process"])
      assert source =~ ~s(warn_s1["Processors<br/>2 processes, )
      assert source =~ ~s(12.0/min, 1.0 failed)
      assert source =~ ~s(hot_s5["Batch processors s3<br/>1 process, )

      for arrow <- ["s0 --> warn_s1", "warn_s1 --> s2", "s2 --> s3", "warn_s1 --> s4"],
          do: assert(source =~ arrow <> "\n")

      assert source =~ "s4 --> hot_s5\n"

      click(view, ".seg button", "Table")
      assert has_element?(view, @stages)
    end

    test "sorts each table by every column, also without a value in some rows" do
      for name <- [MyApp.A, MyApp.B, MyApp.C], do: start_pipeline(name)
      send_messages(MyApp.B, [{:fail, 1}, :ok, :ok])
      send_messages(MyApp.C, [:ok])
      await_counted(MyApp.B, 1)

      view = open()
      assert has_element?(view, "#{@pipelines} th[aria-sort=descending]", "Failed/min")

      for title <- cells(view, "#{@pipelines} th"), said <- ~w[ascending descending] do
        click(view, "#{@pipelines} th button", exactly(title))
        assert has_element?(view, "#{@pipelines} th[aria-sort=#{said}]", title)
      end

      click(view, "#{@pipelines} th button", "Messages/min")
      names = cells(view, "#{@pipelines} tbody td:first-child")
      assert names == ["MyApp.A", "MyApp.C", "MyApp.B"]

      refute has_element?(view, "#{@stages} th[aria-sort]")

      for title <- cells(view, "#{@stages} th"), said <- ~w[ascending descending] do
        click(view, "#{@stages} th button", exactly(title))
        assert has_element?(view, "#{@stages} th[aria-sort=#{said}]", title)
      end

      refute has_element?(view, "p", "In the order that messages go through them.")
      click(view, "#{@stages} th button", "Failed/min")
      stages = cells(view, "#{@stages} tbody td:first-child")
      # The producers and batchers have no failures to count.
      assert Enum.take(stages, -3) == ["Producers", "Batcher default", "Batcher s3"]
      # The other table keeps its own.
      assert has_element?(view, "#{@pipelines} th[aria-sort=ascending]", "Messages/min")
    end

    test "sorts before it cuts to :max_rows" do
      for name <- [MyApp.A, MyApp.B, MyApp.C], do: start_pipeline(name)
      session = %{"page" => Phantom.Dashboard.Broadway, "runtime_opts" => [max_rows: 2]}
      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      render_async(view, @timeout)

      assert has_element?(view, "header .meta", "Top 2 of 3")
      click(view, "#{@pipelines} th button", "Pipeline")
      click(view, "#{@pipelines} th button", "Pipeline")
      assert cells(view, "#{@pipelines} tbody td:first-child") == ["MyApp.C", "MyApp.B"]
      # Without a script to draw it with, there's no map.
      refute has_element?(view, ".seg")
    end
  end

  test "shows the pipelines of each node picked, and each with its own stages" do
    {peer, other} = Peer.start(:dashboard_broadway)
    on_exit(fn -> Peer.stop(peer, other) end)

    BroadwayPipeline.start_on(other,
      name: MyApp.Pipeline,
      processors: [default: [concurrency: 7]]
    )

    start_pipeline(MyApp.Pipeline)
    start_pipeline(MyApp.Here)

    view = open("/runtime/broadway?node=all")
    assert has_element?(view, "header .meta", "3 pipelines")

    assert Enum.sort(rows(view, @pipelines)) ==
             Enum.sort([
               "MyApp.Here #{node()} 9 0",
               "MyApp.Pipeline #{node()} 9 0",
               "MyApp.Pipeline #{other} 14 0"
             ])

    click(
      view,
      "#{@pipelines} tr:has(td:nth-child(2)) button[phx-value-node='#{other}']",
      "MyApp"
    )

    assert has_element?(view, "h2", "on #{other}")
    assert has_element?(view, "#{@stages} tr:nth-child(2)", ~r/Processors\s+max demand 10\s+7/)

    view = open("/runtime/broadway?node=#{other}")
    assert rows(view, @pipelines) == ["MyApp.Pipeline 14 0"]
    refute has_element?(view, "th", "Node")
  end

  test "says when no pipeline runs" do
    view = open()
    assert has_element?(view, ".notes", "No Broadway pipeline runs on #{node()}")
    refute has_element?(view, "table")
  end

  test "is dimmed without broadway, and names what to add" do
    assert has_element?(open("/runtime"), "nav a", "Broadway")

    Library.unload(:broadway, Broadway)
    view = open("/runtime")
    refute has_element?(view, "nav a", "Broadway")
    assert has_element?(view, "nav button[popovertarget=unavailable-broadway]", "Broadway")

    assert has_element?(
             view,
             "#unavailable-broadway[popover]",
             "Add :broadway to the deps in mix.exs"
           )

    assert has_element?(open(), "#broadway p", "Add :broadway to the deps in mix.exs")
  end
end
