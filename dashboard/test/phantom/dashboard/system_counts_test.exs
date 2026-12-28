defmodule Phantom.Dashboard.SystemCountsTest do
  # The System page's processes of each application. Not async: starts nodes, which every
  # node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.Busy
  alias Phantom.DashboardTest.Peer
  alias Phantom.DashboardTest.Stub
  alias Phantom.Tools.Runtime.Collect

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  setup_all do
    nodes =
      for name <- [:dashboard_system_counts_a, :dashboard_system_counts_b] do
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

  defp click(view, text) do
    view |> element("header button", text) |> render_click()
    render_async(view, @timeout)
    view
  end

  defp rows(view, within \\ "#system") do
    for tr <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#{within} tbody tr"),
        do: tr |> LazyHTML.query("td") |> Enum.map(&text/1) |> Enum.take(4)
  end

  defp text(cell), do: cell |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  # A node that lists these applications, and answers a count with the Elixir in `processes`.
  # It tells the test about each read.
  defp seed(node, names, processes) do
    row = %{
      otp_release: "29",
      elixir_version: "1.20.2",
      system_architecture: "aarch64",
      env: %{},
      application_count: length(names),
      applications:
        for(name <- names, do: %{name: name, version: "1.0", description: "", started: true})
    }

    :ok = :erpc.call(node, :persistent_term, :put, [:test, self()])

    Stub.define(node, Collect, """
    def system(_opts) do
      send(:persistent_term.get(:test), {:listed, node()})
      %{rows: [Map.put(#{inspect(row)}, :node, node())], total: 1, notes: []}
    end

    def processes(%{group_by: :application}) do
      send(:persistent_term.get(:test), {:counted, node()})
      #{processes}
    end
    """)
  end

  defp counted(counts, notes \\ []) do
    rows =
      for {key, count, memory, waiting} <- counts,
          do: %{key: key, count: count, memory: memory, message_queue_len: waiting}

    """
    rows = for row <- #{inspect(rows)}, do: Map.put(row, :node, node())
    %{rows: rows, total: length(rows), notes: #{inspect(notes)}}
    """
  end

  test "has the processes, memory and messages waiting of a real application" do
    {peer, node} = Peer.start(:dashboard_system_real)
    on_exit(fn -> Peer.stop(peer, node) end)
    {:ok, _} = :erpc.call(node, :application, :ensure_all_started, [:elixir])

    # Agents alone: a supervisor hibernates a second after its last call, and has less
    # memory then.
    Stub.define(node, Ledger, """
    use Application

    def start(_type, _args) do
      {:ok, _busy} = Agent.start_link(fn -> 1 end, name: Ledger.Busy)
      Agent.start_link(fn -> 2 end)
    end
    """)

    spec =
      {:application, :ledger, vsn: ~c"1.2.3", mod: {Ledger, []}, applications: [:elixir]}

    :ok = :erpc.call(node, :application, :load, [spec])
    :ok = :erpc.call(node, :application, :start, [:ledger])

    node |> :erpc.call(Process, :whereis, [Ledger.Busy]) |> Busy.pile_up(7)
    [count, memory, waiting] = measured(node, :ledger)
    # The two agents, and those that OTP adds.
    assert count > 2 and waiting == 7

    view = open("/runtime/system?node=#{node}")

    assert ["ledger", to_string(count), Phantom.Dashboard.Components.format_bytes(memory), "7"] in rows(
             view
           )
  end

  # With Process.info/2 alone, apart from the code that the page reads with.
  defp measured(node, application) do
    master = :erpc.call(node, :application_controller, :get_master, [application])

    infos =
      for pid <- :erpc.call(node, Process, :list, []),
          info =
            :erpc.call(node, Process, :info, [pid, [:group_leader, :memory, :message_queue_len]]),
          info[:group_leader] == master,
          do: info

    [
      length(infos),
      Enum.sum_by(infos, & &1[:memory]),
      Enum.sum_by(infos, & &1[:message_queue_len])
    ]
  end

  test "opens with the most memory first, and what has no processes last", %{nodes: [node, _]} do
    # As the runtime names what belongs to no application.
    seed(
      node,
      ~w[bandit jason shop],
      counted([
        {"bandit", 212, 2_048, 0},
        {"shop", 1_318, 4_096, 1_204},
        {"(none)", 27, 3_072, 1}
      ])
    )

    view = open("/runtime/system?node=#{node}")

    assert rows(view) == [
             ["shop", "1,318", "4.0 KB", "1,204"],
             ["No application", "27", "3.0 KB", "1"],
             ["bandit", "212", "2.0 KB", "0"],
             ["jason", "none", "", ""]
           ]

    assert has_element?(view, "header .meta", ~r/1,557 processes, counted at \d\d:\d\d:\d\d UTC/)
    refute has_element?(view, "[role=alert]")
    refute has_element?(view, ".notes")
  end

  test "counts apart from the list, once the page is connected and on the button", ctx do
    %{nodes: [node, _]} = ctx
    seed(node, ~w[bandit shop], counted([{"bandit", 2, 2_048, 0}]))

    assert build_conn() |> get("/runtime/system?node=#{node}") |> html_response(200)
    refute_received {_read, ^node}

    view = open("/runtime/system?node=#{node}")
    assert_received {:listed, ^node}
    assert_received {:counted, ^node}
    refute_received {_read, ^node}

    view |> element("th button", "Version") |> render_click()
    render_async(view, @timeout)
    refute_received {_read, ^node}

    click(view, "Recount processes")
    assert_received {:counted, ^node}
    refute_received {_read, ^node}

    click(view, "Refresh")
    assert_received {:listed, ^node}
    assert_received {:counted, ^node}
  end

  test "keeps the list when the count times out, and counts on the button", %{nodes: [node, _]} do
    seed(node, ~w[bandit shop], "Process.sleep(:infinity)")
    view = open("/hurried/system?node=#{node}")

    assert has_element?(
             view,
             "[role=alert]",
             "Couldn't count the processes: #{node} timed out after 1 s."
           )

    assert Enum.map(rows(view), &hd/1) == ~w[bandit shop]
    refute has_element?(view, "th", "Processes")
    assert has_element?(view, "th[aria-sort=ascending]", "Application")

    seed(node, ~w[bandit shop], counted([{"shop", 2, 2_048, 0}]))
    click(view, "Recount processes")
    refute has_element?(view, "[role=alert]")
    assert rows(view) == [["shop", "2", "2.0 KB", "0"], ["bandit", "none", "", ""]]
  end

  test "sorts by name while a sort by a count has none to sort by", %{nodes: [node, _]} do
    seed(node, ~w[bandit shop], counted([{"bandit", 9, 2_048, 0}, {"shop", 2, 4_096, 0}]))
    view = open("/hurried/system?node=#{node}")
    view |> element("th button", "Processes") |> render_click()
    assert Enum.map(rows(view), &hd/1) == ~w[shop bandit]

    seed(node, ~w[bandit shop], "Process.sleep(:infinity)")
    click(view, "Recount processes")
    assert Enum.map(rows(view), &hd/1) == ~w[bandit shop]
    assert has_element?(view, "th[aria-sort=ascending]", "Application")

    # The other way, as it's sorted by its name already.
    view |> element("th button", "Application") |> render_click()
    assert Enum.map(rows(view), &hd/1) == ~w[shop bandit]
  end

  test "doesn't say that an application has none when it didn't look at every process", ctx do
    %{nodes: [node, _]} = ctx
    note = "Looked at the first 100000 processes only."
    seed(node, ~w[bandit shop], counted([{"shop", 100_000, 2_048, 0}], [note]))
    view = open("/runtime/system?node=#{node}")

    assert has_element?(view, ".notes li", note)
    assert rows(view) == [["shop", "100,000", "2.0 KB", "0"], ["bandit", "–", "", ""]]
  end

  test "says it for the node with more processes only", %{nodes: [node, other]} do
    note = "Looked at the first 100000 processes only."
    seed(node, ~w[bandit shop], counted([{"shop", 100_000, 2_048, 0}], [note]))
    seed(other, ~w[bandit shop], counted([{"shop", 2, 2_048, 0}]))
    view = open("/runtime/system?node=all")

    assert ["bandit", "–", "", ""] in rows(view, section(node))
    assert has_element?(view, "#{section(node)} .notes li", note)
    assert ["bandit", "none", "", ""] in rows(view, section(other))
    refute has_element?(view, "#{section(other)} .notes")
  end

  # This node is first, and then those connected, in the order of `Node.list/0`.
  defp section(node),
    do: "#system section:nth-of-type(#{Enum.find_index(Node.list(), &(&1 == node)) + 2})"

  test "has the counts of the nodes that answered", %{nodes: [node, other]} do
    seed(node, ~w[bandit shop], counted([{"shop", 2, 2_048, 0}]))
    seed(other, ~w[bandit shop], "Process.sleep(:infinity)")
    view = open("/hurried/system?node=all")

    assert has_element?(view, "section:has(h2) tbody td", "2.0 KB")
    alert = "Couldn't count the processes: #{other} timed out after 1 s."
    assert has_element?(view, "section [role=alert]", alert)
    refute has_element?(view, "[role=alert]", to_string(node))
  end
end
