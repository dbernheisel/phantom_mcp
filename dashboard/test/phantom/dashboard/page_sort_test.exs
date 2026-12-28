defmodule Phantom.Dashboard.PageSortTest do
  # The pages that have every row, and sort them themselves. Starts nodes, which every node
  # picker lists, and which answer with the rows of a test.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.PostgresRepo
  alias Phantom.DashboardTest.Stub
  alias Phantom.Tools.Runtime.Collect
  alias Phantom.Tools.Runtime.DbStatsCollect
  alias Phantom.Tools.Runtime.MetricsCollect
  alias Phantom.Tools.Runtime.ObanCollect
  alias Phantom.Tools.Runtime.OsCollect
  alias Phantom.Tools.Runtime.PhoenixCollect

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup_all do
    nodes =
      for name <- [:dashboard_page_sort_a, :dashboard_page_sort_b] do
        {peer, node} = Peer.start(name)
        on_exit(fn -> Peer.stop(peer, node) end)
        {:ok, _} = :erpc.call(node, :application, :ensure_all_started, [:elixir])
        node
      end

    %{nodes: nodes}
  end

  defp open(path) do
    {:ok, view, _html} = live(build_conn(), path)
    render_async(view, @timeout)
    view
  end

  defp open(page, node), do: open("/runtime/#{page}?node=#{node}")

  defp click(view, selector, text) do
    view |> element(selector, text) |> render_click()
    render_async(view, @timeout)
    view
  end

  defp sort(view, title), do: click(view, "table:first-of-type th button", exactly(title))
  defp exactly(title), do: ~r/^\s*#{Regex.escape(title)}\s*$/

  defp pick_node(view, page, node) do
    view |> element("##{page}-nodes") |> render_change(%{"node" => to_string(node)})
    render_async(view, @timeout)
    view
  end

  defp cells(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  defp marked(view) do
    for th <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("th"),
        [direction] <- [LazyHTML.attribute(th, "aria-sort")],
        do: {th |> LazyHTML.text() |> String.trim(), direction}
  end

  # The IDs of `seeds`, which are in the order the table opens with: those with the same
  # value stay in it, and those without one are last either way.
  defp in_order(seeds, value, direction) do
    {without, with_value} = Enum.split_with(seeds, &is_nil(value.(&1)))
    Enum.map(Enum.sort_by(with_value, value, direction) ++ without, & &1.id)
  end

  # Clicks each header twice. The first column has a seed's `id`.
  defp assert_sorts(view, seeds, columns, shown \\ 100) do
    assert Enum.sort(cells(view, "th button")) == columns |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    for {title, value} <- columns, {direction, said} <- [asc: "ascending", desc: "descending"] do
      sort(view, title)
      assert marked(view) == [{title, said}]

      assert {title, direction, cells(view, "tbody td:first-child")} ==
               {title, direction, seeds |> in_order(value, direction) |> Enum.take(shown)}
    end
  end

  # In an order that no column has.
  defp shuffled(numbers), do: Enum.sort_by(numbers, &rem(&1 * 37, 113))
  defp padded(number), do: String.pad_leading("#{number}", 3, "0")

  defp assert_no_sorts(view) do
    assert cells(view, "tbody tr") != []
    assert cells(view, "th") != []
    assert cells(view, "th button") == []
    assert marked(view) == []
  end

  describe "Phoenix" do
    # 60 channels and 60 LiveViews, of which the page shows 100.
    defp seed_phoenix(node, numbers \\ 1..60) do
      channels =
        for n <- shuffled(numbers) do
          %{module: "MyApp.C#{padded(n)}", count: n * 2, topics: 61 - n, memory: 1}
        end

      live_views =
        for n <- shuffled(numbers),
            do: %{view: "MyApp.V#{padded(n)}", count: n * 2 - 1, memory: 1}

      Stub.answer(node, PhoenixCollect, :channels, channels, """
      def endpoints(_opts), do: %{rows: [], total: 0, notes: []}

      def live_views(opts) do
        rows = for row <- #{inspect(live_views, limit: :infinity)}, do: Map.put(row, :node, node())
        %{rows: Enum.take(rows, opts.limit), total: length(rows), notes: []}
      end
      """)

      (channels ++ live_views)
      |> Enum.map(&%{id: &1[:module] || &1.view, count: &1.count, topics: &1[:topics]})
      |> Enum.sort_by(& &1.count, :desc)
    end

    test "sorts by each column before it cuts to 100", %{nodes: [node, _other]} do
      seeds = seed_phoenix(node)
      view = open("phoenix", node)
      assert has_element?(view, "header .meta", "100 of 120 channels and LiveViews")
      assert marked(view) == [{"Processes", "descending"}]
      assert cells(view, "tbody td:first-child") == seeds |> Enum.take(100) |> Enum.map(& &1.id)

      assert_sorts(view, seeds, [
        {"Channel / LiveView", & &1.id},
        {"Topics", & &1.topics},
        {"Processes", & &1.count}
      ])
    end

    test "says when it didn't read every row", %{nodes: [node, _other]} do
      channels = for n <- 1..5_001, do: %{module: "C#{n}", count: n, topics: n, memory: 1}

      Stub.answer(node, PhoenixCollect, :channels, channels, """
      def endpoints(_opts), do: %{rows: [], total: 0, notes: []}
      def live_views(_opts), do: %{rows: [], total: 0, notes: []}
      """)

      view = open("phoenix", node)
      note = "Only the first 5,000 of 5,001 rows were read. A sort leaves out the rest."
      assert has_element?(view, ".notes li", note)
      assert has_element?(view, "header .meta", "100 of 5,001 channels and LiveViews")
    end

    test "keeps the sort on Refresh and on another node", %{nodes: [node, other]} do
      seeds = seed_phoenix(node)
      [only | _] = seed_phoenix(other, 1..1)
      view = open("phoenix", node)
      sort(view, "Topics")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Topics", "ascending"}]
      ids = seeds |> in_order(& &1.topics, :asc) |> Enum.take(100)
      assert cells(view, "tbody td:first-child") == ids

      pick_node(view, "phoenix", other)
      assert marked(view) == [{"Topics", "ascending"}]
      assert hd(cells(view, "tbody td:first-child")) == only.id

      pick_node(view, "phoenix", "all")
      sort(view, "Node")
      assert marked(view) == [{"Node", "ascending"}]
      # This one, which runs the page itself.
      assert hd(cells(view, "tbody td:nth-child(2)")) == to_string(node())
      sort(view, "Node")
      assert hd(cells(view, "tbody td:nth-child(2)")) == to_string(other)

      # Without that column, in the order it opens with.
      pick_node(view, "phoenix", node)
      assert marked(view) == [{"Processes", "descending"}]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      Stub.answer(node, PhoenixCollect, :channels, [%{module: "A", count: 1, topics: 1}], """
      def endpoints(_opts), do: %{rows: [], total: 0, notes: []}
      def live_views(_opts), do: %{rows: [], total: 0, notes: []}
      """)

      "phoenix" |> open(node) |> assert_no_sorts()
    end
  end

  describe "Oban" do
    # 110 queues, of which the page shows 100. Every tenth has no producer, and couldn't
    # be counted.
    defp seed_oban(node, numbers \\ 1..110) do
      rows =
        for n <- numbers do
          known? = rem(n, 10) != 0
          producers = if known?, do: [%{node: node, responding: true, paused: false}], else: []

          %{
            queue: "q#{padded(n)}",
            available: if(known?, do: rem(n * 7, 113)),
            executing: rem(n * 11, 113),
            retryable: rem(n * 13, 113),
            scheduled: 0,
            discarded: 0,
            oldest_available_s: if(known?, do: rem(n * 17, 113) * 100),
            available_by_minute: if(n != 1, do: [nil, rem(n * 19, 113), 0]),
            running: if(known?, do: rem(n, 7)),
            limit: if(known?, do: 7 + rem(n, 5)),
            producer_count: length(producers),
            paused_count: 0,
            producers: producers,
            finished_per_min: rem(n * 23, 113) / 1,
            failed_per_min: rem(n * 29, 113) / 1,
            run_p95_ms: if(known?, do: rem(n * 31, 113) * 100),
            wait_p95_ms: if(known?, do: rem(n * 41, 113) * 100)
          }
        end

      Stub.answer(node, ObanCollect, :queues, rows)

      rows
      |> Enum.sort_by(&{-(&1.available || 0), &1.queue})
      |> Enum.map(&Map.put(&1, :id, &1.queue))
    end

    test "sorts by each column before it cuts to 100", %{nodes: [node, _other]} do
      seeds = seed_oban(node)
      view = open("oban", node)
      assert has_element?(view, "header .meta", "Top 100 of 110")
      assert marked(view) == [{"Available", "descending"}]

      assert_sorts(view, seeds, [
        {"Queue", & &1.queue},
        {"Available", & &1.available},
        {"Executing", & &1.executing},
        {"Retryable", & &1.retryable},
        {"Limit used", &(&1.limit && &1.running / &1.limit)},
        {"Oldest wait", & &1.oldest_available_s},
        {"Available, 10 min", &(&1.available_by_minute && Enum.max(tl(&1.available_by_minute)))},
        {"Finished/min", & &1.finished_per_min},
        {"Failed/min", & &1.failed_per_min},
        {"Run p95", & &1.run_p95_ms},
        {"Wait p95", & &1.wait_p95_ms}
      ])
    end

    test "keeps the sort on Refresh and on another node", %{nodes: [node, other]} do
      seeds = seed_oban(node)
      seed_oban(other, 1..2)
      view = open("oban", node)
      sort(view, "Run p95")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Run p95", "ascending"}]
      ids = seeds |> in_order(& &1.run_p95_ms, :asc) |> Enum.take(100)
      assert cells(view, "tbody td:first-child") == ids

      pick_node(view, "oban", other)
      assert marked(view) == [{"Run p95", "ascending"}]
      pick_node(view, "oban", "all")
      assert marked(view) == [{"Run p95", "ascending"}]
      sort(view, "Node")
      assert cells(view, "tbody td:nth-child(2)") == List.duplicate(to_string(node), 100)
      sort(view, "Node")
      assert view |> cells("tbody td:nth-child(2)") |> Enum.take(2) |> Enum.uniq() == ["#{other}"]

      pick_node(view, "oban", node)
      assert marked(view) == [{"Available", "descending"}]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_oban(node, 1..1)
      "oban" |> open(node) |> assert_no_sorts()
    end
  end

  describe "DB stats" do
    defp start_repo(columns, rows) do
      start_supervised!(
        {PostgresRepo, fn _sql -> %{columns: columns, rows: rows, num_rows: length(rows)} end}
      )
    end

    defp open_stats(query, runtime_opts \\ []) do
      session = %{
        "page" => Phantom.Dashboard.DBStats,
        "runtime_opts" => [repo: PostgresRepo] ++ runtime_opts
      }

      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      pick_query(view, query)
    end

    defp pick_query(view, query) do
      view |> element("#page-query") |> render_change(%{"query" => query})
      render_async(view, @timeout)
      view
    end

    defp names(view) do
      column = Enum.find_index(cells(view, "th"), &(&1 == "Name")) + 1
      cells(view, "tbody td:nth-child(#{column})")
    end

    # As PostgreSQL has it: the largest first.
    test "sorts all the rows before it cuts them to 100" do
      sizes = for n <- 130..1//-1, do: ["public", "t#{padded(n)}", n * 500_000]
      start_repo(~w[schema name size], sizes)
      view = open_stats("table_size")

      assert marked(view) == [{"Size", "descending"}]
      assert has_element?(view, "header .meta", "100 of 130 rows")
      refute has_element?(view, ".notes")
      assert hd(cells(view, "tbody td:nth-child(2)")) == "t130"

      sort(view, "Size")
      assert marked(view) == [{"Size", "ascending"}]
      assert cells(view, "tbody td:nth-child(2)") == for(n <- 1..100, do: "t#{padded(n)}")
      sort(view, "Name")
      assert cells(view, "tbody td:nth-child(2)") == for(n <- 1..100, do: "t#{padded(n)}")
      sort(view, "Name")
      assert cells(view, "tbody td:nth-child(2)") == for(n <- 130..31//-1, do: "t#{padded(n)}")
    end

    test "sorts amounts by value, also those the database gives as text" do
      # An interval, as the runtime returns one, pg_size_pretty's and to_char's.
      rows = [
        ["a", Decimal.new("9.5"), "9 kB", "    .50%", "2 days, 30 seconds", true, " 1,234"],
        ["b", Decimal.new("10.25"), "8192 bytes", "  99.00%", "1 month, 0 seconds", false, nil],
        ["c", nil, "10 MB", "   9.00%", "3600.500000 seconds", nil, "    56"]
      ]

      start_repo(~w[name ratio size share age granted rowcount], rows)
      view = open_stats("locks")

      # Those without a value are last either way.
      for {title, ascending, without} <- [
            {"Ratio", ~w[a b], ~w[c]},
            {"Size", ~w[b a c], []},
            {"Share", ~w[a c b], []},
            {"Age", ~w[c a b], []},
            {"Granted", ~w[b a], ~w[c]},
            {"Rowcount", ~w[c a], ~w[b]}
          ] do
        sort(view, title)
        assert {title, names(view)} == {title, ascending ++ without}
        sort(view, title)
        assert {title, names(view)} == {title, Enum.reverse(ascending) ++ without}
      end
    end

    test "has empty text last either way" do
      start_repo(~w[name reason], [["a", ""], ["b", "x"], ["c", nil], ["d", "y"]])
      view = open_stats("locks")
      sort(view, "Reason")
      assert names(view) == ~w[b d a c]
      sort(view, "Reason")
      assert names(view) == ~w[d b a c]
    end

    test "sorts versions by their numbers and dates by time" do
      rows = [
        ["hstore", "1.10", "2026-02-01 00:00"],
        ["citext", "1.9", "2026-01-31 23:59"]
      ]

      start_repo(~w[name installed_version last_vacuum], rows)
      view = open_stats("extensions")
      sort(view, "Installed version")
      assert names(view) == ~w[citext hstore]
      sort(view, "Last vacuum")
      assert names(view) == ~w[citext hstore]
    end

    test "says so when no column has the order of the database" do
      start_repo(~w[name ratio], [["table hit rate", 0.9], ["index hit rate", 0.99]])
      view = open_stats("cache_hit")
      assert marked(view) == []
      assert has_element?(view, "p", "In the order the database returned them.")
      sort(view, "Name")
      refute has_element?(view, "p", "In the order the database returned them.")
    end

    test "keeps the sort on Refresh, and starts over with another statistic" do
      start_repo(~w[schema name size], [["public", "b", 2], ["public", "a", 1]])
      view = open_stats("table_size")
      sort(view, "Name")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Name", "ascending"}]
      assert cells(view, "tbody td:nth-child(2)") == ~w[a b]

      pick_query(view, "index_size")
      assert marked(view) == [{"Size", "descending"}]
    end

    test "keeps the sort on another node", %{nodes: [node, other]} do
      for {node, rows} <- [{node, [{"b", 2}, {"a", 1}]}, {other, [{"d", 4}, {"c", 3}]}] do
        rows = for {name, size} <- rows, do: %{"name" => name, "size" => size, repo: PostgresRepo}

        Stub.answer(node, DbStatsCollect, :stats, rows, """
        def repos(_allowed), do: %{rows: [%{node: node(), repos: [#{inspect(inspect(PostgresRepo))}]}], total: 1, notes: []}
        """)
      end

      start_repo(~w[name size], [["f", 6], ["e", 5]])
      view = open_stats("table_size")
      pick_node(view, "page", node)
      sort(view, "Name")
      assert cells(view, "tbody td:first-child") == ~w[a b]
      pick_node(view, "page", other)
      assert marked(view) == [{"Name", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[c d]
      pick_node(view, "page", "all")
      assert marked(view) == [{"Name", "ascending"}]
      assert cells(view, "tbody td:nth-child(2)") == ~w[a b c d e f]
      sort(view, "Node")
      nodes = cells(view, "tbody td:first-child")
      assert nodes == Enum.sort(nodes)

      pick_node(view, "page", node)
      assert marked(view) == [{"Size", "descending"}]
    end

    test "sorts SQL by its text, highlighted or not" do
      start_repo(~w[pid query], [[1, "SELECT 2"], [2, "SELECT 1"]])

      view = open_stats("long_running_queries", sql_text: true)
      sort(view, "Query")
      assert cells(view, "tbody td:first-child") == ~w[2 1]
      assert has_element?(view, "td code .l-keyword", "SELECT")
    end

    test "has nothing to sort in one row" do
      start_repo(~w[schema name size], [["public", "orders", 1]])
      "table_size" |> open_stats() |> assert_no_sorts()
    end
  end

  describe "System" do
    # Without `counts`, the page has only the applications.
    defp seed_system(node, apps, counts \\ nil) do
      apps =
        for {name, version, description, started} <- apps,
            do: %{name: name, version: version, description: description, started: started}

      row = %{
        otp_release: "29",
        elixir_version: "1.20.2",
        system_architecture: "aarch64",
        env: %{},
        application_count: length(apps),
        applications: apps
      }

      count_rows = for {name, count} <- counts || %{}, do: Map.put(count, :key, name)

      Stub.answer(
        node,
        Collect,
        :system,
        [row],
        counts &&
          """
          def processes(_opts) do
            rows = for row <- #{inspect(count_rows)}, do: Map.put(row, :node, node())
            %{rows: rows, total: length(rows), notes: []}
          end
          """
      )

      Enum.map(apps, &Map.put(&1, :id, &1.name))
    end

    @apps [
      {"bandit", "1.10.0", "A web server", true},
      {"mint", "1.9.0", "Small HTTP client", false},
      {"plug", "2.0.0", "Compose web apps", true}
    ]

    test "sorts by each column", %{nodes: [node, _other]} do
      seeds = seed_system(node, @apps)
      view = open("system", node)
      assert marked(view) == [{"Application", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[bandit mint plug]
      # The other way, as it's sorted by its name already.
      sort(view, "Application")
      assert marked(view) == [{"Application", "descending"}]
      sort(view, "Started")

      assert_sorts(view, seeds, [
        {"Application", & &1.name},
        {"Version", &Enum.find_index(~w[1.9.0 1.10.0 2.0.0], fn vsn -> vsn == &1.version end)},
        {"Description", & &1.description},
        {"Started", & &1.started}
      ])
    end

    test "sorts by each count", %{nodes: [node, _other]} do
      counts = %{
        "bandit" => %{count: 12, memory: 900 * 1_024, message_queue_len: 3},
        "mint" => %{count: 2, memory: 2 * 1_024 ** 2, message_queue_len: 40},
        "plug" => %{count: 100, memory: 10_000, message_queue_len: 0}
      }

      seeds = seed_system(node, @apps ++ [{"zlib", "1.0", "Unused", true}], counts)
      view = open("system", node)
      assert marked(view) == [{"Memory", "descending"}]
      assert cells(view, "tbody td:first-child") == ~w[mint bandit plug zlib]

      assert_sorts(view, seeds, [
        {"Application", & &1.name},
        {"Processes", &counts[&1.name][:count]},
        {"Memory", &counts[&1.name][:memory]},
        {"Messages waiting", &counts[&1.name][:message_queue_len]},
        {"Version",
         &Enum.find_index(~w[1.0 1.9.0 1.10.0 2.0.0], fn vsn -> vsn == &1.version end)},
        {"Description", & &1.description},
        {"Started", & &1.started}
      ])
    end

    test "sorts all of a list that wouldn't fit a model's context", %{nodes: [node, _other]} do
      # About 90 KB.
      apps = for n <- 1..600, do: {"app#{padded(n)}", "1.0.#{n}", String.duplicate("a", 80), true}
      seed_system(node, apps)
      view = open("system", node)
      refute has_element?(view, ".notes")
      assert length(cells(view, "tbody tr")) == 600
      sort(view, "Version")
      sort(view, "Version")
      assert hd(cells(view, "tbody td:first-child")) == "app600"
    end

    test "has empty cells last either way", %{nodes: [node, _other]} do
      seed_system(node, [
        {"a", "", "", true},
        {"b", "1.0", "Text", true},
        {"c", "2.0", "Web", true}
      ])

      view = open("system", node)

      for title <- ["Version", "Description"] do
        sort(view, title)
        assert cells(view, "tbody td:first-child") == ~w[b c a]
        sort(view, title)
        assert cells(view, "tbody td:first-child") == ~w[c b a]
      end
    end

    test "keeps the sort on Refresh and on other nodes", %{nodes: [node, other]} do
      seed_system(node, @apps)
      seed_system(other, Enum.take(@apps, 2))
      view = open("system", node)
      sort(view, "Version")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Version", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[mint bandit plug]
      pick_node(view, "system", other)
      assert cells(view, "tbody td:first-child") == ~w[mint bandit]
      pick_node(view, "system", "all")
      # A table for each node.
      assert marked(view) == List.duplicate({"Version", "ascending"}, 3)
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_system(node, Enum.take(@apps, 1))
      "system" |> open(node) |> assert_no_sorts()
    end
  end

  describe "OS" do
    @gb 1024 ** 3

    defp seed_os(node, disks) do
      disks =
        for {mount, gb, used} <- disks,
            do: %{mounted_on: mount, total_bytes: gb * @gb, used_percent: used}

      row = %{
        cpu_percent: 23.5,
        load_1m: 0.42,
        load_5m: 0.51,
        load_15m: 0.48,
        memory: nil,
        swap: nil,
        disk_count: length(disks),
        disks: disks
      }

      Stub.answer(node, OsCollect, :os, [row])
      Enum.map(disks, &Map.put(&1, :id, &1.mounted_on))
    end

    @disks [{"/", 460, 61}, {"/data", 2_000, 9}, {"/boot", 1, 8}]

    test "sorts by each column", %{nodes: [node, _other]} do
      seeds = seed_os(node, @disks)
      view = open("os", node)
      assert marked(view) == [{"Used", "descending"}]
      assert cells(view, "tbody td:first-child") == ~w[/ /data /boot]

      assert_sorts(view, seeds, [
        {"Disk", & &1.mounted_on},
        {"Size", & &1.total_bytes},
        {"Used", & &1.used_percent}
      ])
    end

    test "keeps the sort on Refresh and on another node", %{nodes: [node, other]} do
      seed_os(node, @disks)
      seed_os(other, Enum.take(@disks, 2))
      view = open("os", node)
      sort(view, "Size")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Size", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[/boot / /data]
      pick_node(view, "os", other)
      assert marked(view) == [{"Size", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[/ /data]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_os(node, Enum.take(@disks, 1))
      "os" |> open(node) |> assert_no_sorts()
    end
  end

  describe "Supervisors" do
    # Each child after its supervisor, as the runtime returns them.
    defp seed_supervisors(node, children) do
      rows =
        for {depth, id, type} <- children do
          %{
            supervisor: "MyApp.Supervisor",
            application: "my_app",
            depth: depth,
            id: id,
            pid: "#PID<0.1.0>",
            status: "running",
            type: type,
            module: nil,
            linked_to: nil,
            error: nil
          }
        end

      Stub.answer(node, Collect, :supervisors, rows, """
      def processes(_opts), do: %{rows: [], total: 0, notes: []}
      """)
    end

    @children [
      {0, "Mailer", "worker"},
      {0, "Workers", "supervisor"},
      {1, "second", "worker"},
      {1, "first", "supervisor"},
      {2, "z", "worker"},
      {1, "third", "worker"},
      {0, "Cache", "supervisor"},
      {1, "only", "worker"}
    ]

    test "sorts the children below each supervisor, and keeps the tree", %{nodes: [node, _]} do
      seed_supervisors(node, @children)
      view = open("supervisors", node)

      assert marked(view) == []
      assert has_element?(view, "p", "The children are in their supervisor's own order.")

      opens_with = ~w[MyApp.Supervisor Mailer Workers second first z third Cache only]
      assert cells(view, "tbody td:first-child") == opens_with

      for {title, ascending, descending} <- [
            {"Process", ~w[Cache only Mailer Workers first z second third],
             ~w[Workers third second first z Mailer Cache only]},
            {"Kind", ~w[Workers first z second third Cache only Mailer],
             ~w[Mailer Workers second third first z Cache only]},
            {"Children", ~w[Cache only Workers first z second third Mailer],
             ~w[Workers first z second third Cache only Mailer]}
          ] do
        sort(view, title)
        assert marked(view) == [{title, "ascending"}]
        names = cells(view, "tbody td:first-child")
        assert {title, names} == {title, ["MyApp.Supervisor" | ascending]}
        sort(view, title)
        assert marked(view) == [{title, "descending"}]
        names = cells(view, "tbody td:first-child")
        assert {title, names} == {title, ["MyApp.Supervisor" | descending]}
      end

      refute has_element?(view, "p", "own order")
      assert cells(view, "thead th button") == ["Process", "Kind", "Children"]
    end

    test "keeps the sort on Refresh and on another node", %{nodes: [node, other]} do
      seed_supervisors(node, @children)
      seed_supervisors(other, Enum.take(@children, 2))
      view = open("supervisors", node)
      sort(view, "Process")
      sort(view, "Process")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Process", "descending"}]
      click(view, ".tabs button", to_string(other))
      assert marked(view) == [{"Process", "descending"}]
      assert cells(view, "tbody td:first-child") == ~w[MyApp.Supervisor Workers Mailer]
    end
  end

  describe "Supervisors with one child each" do
    test "have nothing to sort", %{nodes: [node, _other]} do
      seed_supervisors(node, [{0, "Workers", "supervisor"}, {1, "only", "worker"}])
      view = open("supervisors", node)
      assert_no_sorts(view)
      refute has_element?(view, "p", "own order")
    end
  end

  describe "Metrics" do
    defp seed_metrics(node, rows) do
      rows =
        for {{source, name, unit, count, sum, p95}, rank} <- Enum.with_index(rows) do
          %{
            rank: rank,
            source: source,
            name: name,
            tags: %{"method" => String.reverse(name)},
            unit: unit,
            count: count,
            sum: sum,
            last: sum,
            avg: p95,
            p95: p95,
            first_at: "2025-12-23T14:26:#{10 + count}.000000Z",
            last_at: "2025-12-23T14:27:40.000000Z"
          }
        end

      Stub.answer(node, MetricsCollect, :metrics, rows)
    end

    defp open_metrics(node, runtime_opts \\ []) do
      session = %{
        "page" => Phantom.Dashboard.Metrics,
        "runtime_opts" => [metrics: Phantom.DashboardTest.Metrics] ++ runtime_opts
      }

      {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
      pick_node(view, "page", node)
    end

    defp names(view, table), do: cells(view, "#page-#{table} tbody td:first-child")

    defp sort_table(view, table, title),
      do: click(view, "#page-#{table} th button", exactly(title))

    @metrics [
      {"buffer", "b", "millisecond", 3, 9, 9},
      {"buffer", "a", "second", 1, 1, 1},
      {"buffer", "c", "microsecond", 2, 10, 10},
      {"buffer", "d", "kilobyte", 5, 900, nil},
      {"buffer", "e", "megabyte", 4, 1, nil}
    ]

    test "sorts by each column, durations and sizes by value", %{nodes: [node, _other]} do
      seed_metrics(node, @metrics)
      view = open_metrics(node)
      assert marked(view) == []
      # Before the table and outside its ID, it would take the header's focus when it goes.
      assert has_element?(view, "#page-window > p", "In the order your application lists them.")
      assert names(view, "window") == ~w[b a c d e]

      for {title, ascending, without} <- [
            {"Metric", ~w[a b c d e], []},
            {"Tags", ~w[a b c d e], []},
            {"Events", ~w[a c b e d], []},
            # The sizes, and then the durations.
            {"Sum", ~w[d e c b a], []},
            {"Last", ~w[d e c b a], []},
            {"Mean", ~w[c b a], ~w[d e]},
            {"p95", ~w[c b a], ~w[d e]}
          ] do
        sort(view, title)
        assert {title, names(view, "window")} == {title, ascending ++ without}
        sort(view, title)
        assert {title, names(view, "window")} == {title, Enum.reverse(ascending) ++ without}
      end
    end

    test "has those without tags last either way", %{nodes: [node, _other]} do
      tags = %{"a" => %{}, "b" => %{"m" => "x"}, "c" => %{}, "d" => %{"m" => "a"}}

      rows =
        for {name, tags} <- tags do
          %{rank: 0, source: "buffer", name: name, tags: tags, unit: "unit", count: 1, sum: 1}
        end

      Stub.answer(node, MetricsCollect, :metrics, rows)
      view = open_metrics(node)
      sort(view, "Tags")
      assert names(view, "window") == ~w[d b a c]
      sort(view, "Tags")
      assert names(view, "window") == ~w[b d a c]
    end

    test "sorts the history on its own, and keeps both sorts", %{nodes: [node, other]} do
      history = [{"history", "x", "unit", 2, 5, 5}, {"history", "y", "unit", 1, 6, 6}]
      seed_metrics(node, @metrics ++ history)
      seed_metrics(other, @metrics ++ history)
      view = open_metrics(node)
      sort_table(view, "window", "Metric")
      sort_table(view, "history", "From, UTC")
      assert names(view, "history") == ~w[y x]
      assert names(view, "window") == ~w[a b c d e]
      sort_table(view, "history", "Sum")
      sort_table(view, "history", "Sum")
      click(view, "header button", "Refresh")
      assert names(view, "history") == ~w[y x]
      pick_node(view, "page", other)
      assert marked(view) == [{"Metric", "ascending"}, {"Sum", "descending"}]
      assert names(view, "window") == ~w[a b c d e]
    end

    test "sorts all of them before it cuts them", %{nodes: [node, _other]} do
      seed_metrics(node, @metrics)
      view = open_metrics(node, max_rows: 2)
      assert names(view, "window") == ~w[b a]
      assert has_element?(view, "p", "Showing 2 of 5.")
      sort(view, "Metric")
      sort(view, "Metric")
      assert names(view, "window") == ~w[e d]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_metrics(node, Enum.take(@metrics, 1))
      node |> open_metrics() |> assert_no_sorts()
    end
  end

  describe "a trace" do
    # What the runtime returns of one, on a node that runs none.
    defp seed_trace(node, rows) do
      :ok = :erpc.call(node, :persistent_term, :put, [:dashboard_traced, rows])

      Stub.define(node, Phantom.Tools.Runtime, """
      def trace(_args, opts), do: traced(opts)
      def call_latency(_args, opts), do: traced(opts)

      defp traced(opts) do
        rows = for row <- :persistent_term.get(:dashboard_traced), do: Map.put(row, :node, node())
        shown = Enum.take(rows, opts[:max_rows] || 100)
        {:ok, %{rows: shown, total: length(rows), notes: [], errors: []}}
      end
      """)
    end

    defp run_trace(view, params) do
      view |> element("form.start") |> render_change(params)
      view |> element("form.start") |> render_submit(params)
      render_async(view, @timeout)
      view
    end

    @calls %{"mode" => "calls", "target" => "MyApp.Billing"}

    test "of a module's functions sorts by each column before the cut", %{nodes: [node, _]} do
      rows =
        for n <- 110..1//-1,
            do: %{function: "f#{padded(n)}/1", calls: rem(n * 7, 113), time_us: n * 100}

      seed_trace(node, rows)
      view = "trace" |> open(node) |> run_trace(@calls)
      assert marked(view) == [{"Time", "descending"}]
      assert has_element?(view, "p", "Showing 100 of 110.")
      seeds = Enum.map(rows, &Map.put(&1, :id, &1.function))
      columns = [{"Function", & &1.function}, {"Calls", & &1.calls}, {"Time", & &1.time_us}]
      assert_sorts(view, seeds, columns)
    end

    test "of messages sorts by each column", %{nodes: [node, _other]} do
      rows =
        for {sender, kind, count} <- [{"a", "z", 10}, {"b", "x", 9}, {"c", "y", 1}],
            do: %{sender: sender, kind: kind, count: count}

      seed_trace(node, rows)
      params = %{"mode" => "messages_to", "target" => "MyApp.Billing"}
      view = "trace" |> open(node) |> run_trace(params)
      assert marked(view) == [{"Count", "descending"}]
      seeds = Enum.map(rows, &Map.put(&1, :id, &1.sender))
      columns = [{"Sender", & &1.sender}, {"Message", & &1.kind}, {"Count", & &1.count}]
      assert_sorts(view, seeds, columns)
    end

    test "of exits opens in the order they happened", %{nodes: [node, _other]} do
      rows =
        for {event, other, detail} <- [
              {"spawn", "b", nil},
              {"link", "a", "x"},
              {"exit", nil, "w"}
            ],
            do: %{event: event, other: other, detail: detail}

      seed_trace(node, rows)
      params = %{"mode" => "exits", "target" => "MyApp.Billing"}
      view = "trace" |> open(node) |> run_trace(params)
      assert marked(view) == []
      assert has_element?(view, "p", "In the order it happened.")
      seeds = Enum.map(rows, &Map.put(&1, :id, &1.event))
      columns = [{"Event", & &1.event}, {"With", & &1.other}, {"Detail", & &1.detail}]
      assert_sorts(view, seeds, columns)
      refute has_element?(view, "p", "In the order it happened.")
    end

    test "keeps the sort on Refresh, in the next trace and on another node",
         %{nodes: [node, other]} do
      for {node, names} <- [{node, ~w[b a]}, {other, ~w[d c]}] do
        rows =
          for {name, n} <- Enum.with_index(names), do: %{function: name, calls: n, time_us: 9 - n}

        seed_trace(node, rows)
      end

      view = "trace" |> open(node) |> run_trace(@calls)
      sort(view, "Function")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"Function", "ascending"}]
      pick_node(view, "trace", other)
      run_trace(view, @calls)
      assert marked(view) == [{"Function", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[c d]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_trace(node, [%{function: "a", calls: 1, time_us: 1}])
      "trace" |> open(node) |> run_trace(@calls) |> assert_no_sorts()
    end

    defp latency_rows(count) do
      messages =
        for n <- count..1//-1 do
          %{
            section: if(rem(n, 2) == 0, do: "calls", else: "messages"),
            request: "m#{padded(n)}",
            count: rem(n * 7, 113),
            wait_p50_us: rem(n * 11, 113) * 100,
            wait_p95_us: rem(n * 13, 113) * 100,
            handle_p50_us: rem(n * 17, 113) * 100,
            handle_p95_us: rem(n * 19, 113) * 100,
            handle_max_us: rem(n * 23, 113) * 100
          }
        end

      callers =
        for n <- count..1//-1 do
          %{
            section: "callers",
            caller: "#PID<0.#{n}.0>",
            name: "c#{padded(n)}",
            calls: rem(n * 7, 113),
            blocked_total_us: n * 100,
            blocked_max_us: rem(n * 11, 113) * 100
          }
        end

      summary = %{
        section: "summary",
        process: "#PID<0.9.0>",
        busy_percent: 1.5,
        handled: 9,
        message_queue_len: 0
      }

      [summary | messages ++ callers]
    end

    test "of a GenServer sorts its two tables apart, before the cut", %{nodes: [node, other]} do
      rows = latency_rows(110)
      seed_trace(node, rows)
      seed_trace(other, rows)
      params = %{"target" => "MyApp.Billing"}
      view = "call-latency" |> open(node) |> run_trace(params)
      assert marked(view) == [{"Blocked in all", "descending"}]

      assert has_element?(
               view,
               "p",
               "Calls first, and those that took the most time in all first."
             )

      assert has_element?(view, "p", "Showing 100 of 110.")

      calls = Enum.filter(rows, &(&1.section == "calls"))
      messages = calls ++ Enum.filter(rows, &(&1.section == "messages"))
      callers = Enum.filter(rows, &(&1.section == "callers"))

      for {label, rows, columns} <- [
            {"Messages", Enum.map(messages, &Map.put(&1, :id, &1.request)),
             [
               {"Message", & &1.request},
               {"Count", & &1.count},
               {"Wait p50", & &1.wait_p50_us},
               {"Wait p95", & &1.wait_p95_us},
               {"Handling p50", & &1.handle_p50_us},
               {"Handling p95", & &1.handle_p95_us},
               {"Handling max", & &1.handle_max_us}
             ]},
            {"Callers", Enum.map(callers, &Map.put(&1, :id, &1.name)),
             [
               {"Caller", & &1.name},
               {"Calls", & &1.calls},
               {"Longest", & &1.blocked_max_us},
               {"Blocked in all", & &1.blocked_total_us}
             ]}
          ],
          {title, value} <- columns,
          direction <- [:asc, :desc] do
        click(view, "[aria-label=#{label}] th button", exactly(title))

        assert {title, direction, cells(view, "[aria-label=#{label}] tbody td:first-child")} ==
                 {title, direction, rows |> in_order(value, direction) |> Enum.take(100)}
      end

      sorts = [{"Handling max", "descending"}, {"Blocked in all", "descending"}]
      assert marked(view) == sorts
      click(view, "header button", "Refresh")
      pick_node(view, "call-latency", other)
      run_trace(view, params)
      assert marked(view) == sorts
    end

    test "of a GenServer has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_trace(node, latency_rows(1))
      view = "call-latency" |> open(node) |> run_trace(%{"target" => "MyApp.Billing"})
      assert_no_sorts(view)
    end
  end

  describe "Overview" do
    defp seed_overview(node, allocators) do
      allocators =
        for {name, used, allocated, most} <- allocators do
          %{
            name: name,
            used_bytes: used,
            allocated_bytes: allocated,
            max_allocated_bytes: most
          }
        end

      row = %{
        memory: %{total: 1, processes: 1, ets: 1, binary: 1, atom: 1},
        process_count: 1,
        port_count: 1,
        atom_count: 1,
        ets_count: 1,
        uptime_ms: 1,
        io_input_bytes: 1,
        io_output_bytes: 1,
        cpu_run_queue: 0,
        io_run_queue: 0,
        otp_release: "29",
        elixir_version: "1.20.2",
        applications: [],
        delta: %{memory: %{total: 0}},
        allocators: allocators
      }

      Stub.answer(node, Collect, :memory, [row], """
      def system(opts), do: memory(opts)
      """)

      Enum.map(allocators, &Map.put(&1, :id, &1.name))
    end

    defp open_allocators(node) do
      view = open("overview", node)
      view |> element("#overview-allocators") |> render_change(%{"allocators" => "true"})
      render_async(view, @timeout)
      view
    end

    @allocators [
      {"eheap_alloc", 900 * 1_024, 9 * 1_024 ** 2, 9 * 1_024 ** 2},
      {"binary_alloc", 2 * 1_024 ** 2, 3 * 1_024 ** 2, 10 * 1_024 ** 2},
      {"ll_alloc", 10_000, 20_000, 30_000}
    ]

    test "sorts the allocators by each column", %{nodes: [node, _other]} do
      seeds = seed_overview(node, @allocators)
      view = open_allocators(node)
      assert marked(view) == [{"Allocated", "descending"}]
      assert cells(view, "tbody td:first-child") == Enum.map(seeds, & &1.id)

      assert_sorts(view, seeds, [
        {"Allocator", & &1.name},
        {"In use", & &1.used_bytes},
        {"Allocated", & &1.allocated_bytes},
        {"Highest since start", & &1.max_allocated_bytes}
      ])
    end

    test "keeps the sort on Refresh and on another node", %{nodes: [node, other]} do
      seed_overview(node, @allocators)
      seed_overview(other, Enum.take(@allocators, 2))
      view = open_allocators(node)
      sort(view, "In use")
      click(view, "header button", "Refresh")
      assert marked(view) == [{"In use", "ascending"}]
      pick_node(view, "overview", other)
      assert marked(view) == [{"In use", "ascending"}]
      assert cells(view, "tbody td:first-child") == ~w[eheap_alloc binary_alloc]
    end

    test "has nothing to sort in one row", %{nodes: [node, _other]} do
      seed_overview(node, Enum.take(@allocators, 1))
      node |> open_allocators() |> assert_no_sorts()
    end
  end
end
