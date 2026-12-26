defmodule Phantom.Dashboard.ErrorsTest do
  # Not async: a buffer keeps what any other test logs as an error.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Errors
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phantom.Tools.Runtime.ErrorBuffer
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(runtime_opts) do
    session = %{"page" => Errors, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  defp crash(times) do
    capture_log(fn ->
      for _time <- 1..times do
        {:ok, pid} = Task.start(fn -> raise KeyError, key: :secret, term: %{} end)
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
      end
    end)
  end

  test "groups the errors the node keeps, with where and when", %{test: test} do
    start_supervised!({ErrorBuffer, name: test})
    crash(2)
    view = open(buffer: test)

    assert has_element?(view, "header", "1 kind of error")
    assert has_element?(view, "tbody tr", "KeyError")
    assert has_element?(view, "tbody tr", "errors_test.exs")
    assert has_element?(view, "tbody tr td.num", "2")
    assert has_element?(view, "tbody tr time", ~r/^\s*\d\d:\d\d:\d\d\s*$/)
    refute has_element?(view, "th", "Node")
    refute render(view) =~ "secret"
  end

  test "names each error's node while it shows all of them", %{test: test} do
    start_supervised!({ErrorBuffer, name: test})
    crash(1)
    view = open(buffer: test)

    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    assert has_element?(view, "th", "Node")
    assert has_element?(view, "tbody tr", to_string(node()))
  end

  describe "past 100 kinds" do
    # Each from a process of its own name. Those of the first name are the oldest, and
    # the ones there are the most of.
    setup %{test: test} do
      start_supervised!({ErrorBuffer, name: test})

      capture_log(fn ->
        for _time <- 1..3, do: crash_as(:dashboard_error_first, ArgumentError)
        for n <- 101..205, do: crash_as(:"dashboard_error_#{n}", KeyError)
      end)

      %{opts: [buffer: test, max_bytes: 1_000_000]}
    end

    defp crash_as(name, exception) do
      {:ok, pid} =
        Task.start(fn ->
          Process.register(self(), name)
          fail(exception)
        end)

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end

    defp fail(ArgumentError), do: raise(ArgumentError)
    defp fail(KeyError), do: raise(KeyError, key: :key, term: %{})

    defp click(view, selector, text) do
      view |> element(selector, text) |> render_click()
      render_async(view, @timeout)
    end

    defp cells(view, column) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("tbody td:nth-child(#{column})")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    defp first?(view), do: has_element?(view, "tbody tr", ":dashboard_error_first")

    test "opens with the latest first, which its header marks", %{opts: opts} do
      view = open(opts)
      assert has_element?(view, "header", "106 kinds of errors")
      assert length(cells(view, 1)) == 100
      assert has_element?(view, "th[aria-sort=descending]", "Last seen, UTC")
      assert hd(cells(view, 1)) =~ ":dashboard_error_205"
      refute first?(view)
    end

    test "sorts by each column before it cuts to 100", %{opts: opts} do
      view = open(opts)

      for {title, column, value, first_when} <- [
            {"Error", 1, &Function.identity/1, :asc},
            {"Where", 2, &Function.identity/1, nil},
            {"Count", 3, &String.to_integer/1, :desc},
            {"Last seen, UTC", 4, &Function.identity/1, :asc}
          ],
          {direction, said} <- [asc: "ascending", desc: "descending"] do
        click(view, "th button", title)
        assert has_element?(view, "th[aria-sort=#{said}]", title)
        refute has_element?(view, "th[aria-sort] ~ th[aria-sort]")
        values = view |> cells(column) |> Enum.map(value)
        assert length(values) == 100
        assert values == Enum.sort(values, direction)
        if first_when, do: assert(first?(view) == (direction == first_when))
      end
    end

    test "stays sorted on Refresh and for all nodes", %{opts: opts} do
      view = open(opts)
      click(view, "th button", "Error")
      click(view, "header button", "Refresh")
      assert has_element?(view, "th[aria-sort=ascending]", "Error")

      for node <- ["all", to_string(node())] do
        view |> element("#page-nodes") |> render_change(%{"node" => node})
        render_async(view, @timeout)
        assert has_element?(view, "th[aria-sort=ascending]", "Error")
        assert hd(cells(view, 1)) =~ ":dashboard_error_first"
      end
    end
  end

  test "sorts by node while it shows all of them", %{test: test} do
    {peer, other} = Peer.start(:dashboard_errors_sorted)
    on_exit(fn -> Peer.stop(peer, other) end)
    buffer = Supervisor.child_spec({ErrorBuffer, name: test}, [])
    {:ok, _pid} = :erpc.call(other, :supervisor, :start_child, [:kernel_safe_sup, buffer])
    :ok = :erpc.call(other, :logger, :error, [~c"failed"])
    start_supervised!({ErrorBuffer, name: test})
    crash(1)

    view = open(buffer: test)
    view |> element("#page-nodes") |> render_change(%{"node" => "all"})
    render_async(view, @timeout)
    nodes = Enum.sort([to_string(node()), to_string(other)])

    click(view, "th button", "Node")
    assert cells(view, 3) == nodes
    click(view, "th button", "Node")
    assert cells(view, 3) == Enum.reverse(nodes)
  end

  # Without an ErrorBuffer, only one read at a time can listen on a node.
  test "keeps its rows when a header is clicked twice during one read", %{test: test} do
    capture_log(fn ->
      failing = start_supervised!({Task, &keep_failing/0})
      view = open(buffer: test, max_window_ms: 200)
      assert has_element?(view, "tbody tr", "KeyError")

      for _twice <- 1..2, do: view |> element("th button", "Error") |> render_click()
      render_async(view, @timeout)
      assert has_element?(view, "tbody tr", "KeyError")
      assert has_element?(view, "th[aria-sort=ascending]", "Error")
      refute has_element?(view, ".notes", "already listening")

      click(view, "th button", "Error")
      assert has_element?(view, "tbody tr", "KeyError")
      assert has_element?(view, "th[aria-sort=descending]", "Error")
      assert Process.alive?(failing)
    end)
  end

  defp keep_failing do
    Task.start(fn -> fail(KeyError) end)

    receive do
    after
      10 -> keep_failing()
    end
  end

  test "says when there are none", %{test: test} do
    start_supervised!({ErrorBuffer, name: test})
    view = open(buffer: test)
    assert has_element?(view, "#page", "No errors")
    refute has_element?(view, "table")
  end

  test "says how to keep errors without an ErrorBuffer", %{test: test} do
    view = open(buffer: test, max_window_ms: 20)
    assert has_element?(view, "#page", "No errors")
    assert has_element?(view, ".notes", "Add Phantom.Tools.Runtime.ErrorBuffer")
  end

  defp render_result(fields) do
    result =
      Map.merge(
        %{
          rows: [],
          total: 0,
          truncated: false,
          notes: [],
          errors: [],
          read_at: ~U[2026-12-23 14:02:11Z],
          took_ms: 5_000,
          sort: {"last_at", :desc}
        },
        fields
      )

    (&Errors.render/1)
    |> render_component(%{
      id: "errors",
      myself: %Phoenix.LiveComponent.CID{cid: 1},
      picker_target: nil,
      nodes: ["a@host", "b@host"],
      selected: "all",
      errors: AsyncResult.ok(result)
    })
    |> LazyHTML.from_fragment()
  end

  test "dates an error from another day" do
    row = %{node: "a@host", who: nil, where: "a.ex:1", why: "KeyError", count: 1}

    rows = [
      Map.put(row, :last_at, "2026-12-23T00:00:01.000000Z"),
      Map.put(row, :last_at, "2026-12-22T23:59:59.000000Z")
    ]

    times = %{rows: rows, total: 2} |> render_result() |> LazyHTML.query("time")

    assert Enum.map(times, &(&1 |> LazyHTML.text() |> String.trim())) ==
             ["00:00:01", "2026-12-22 23:59:59"]
  end

  test "says that only the nodes that answered had none" do
    page = render_result(%{errors: [%{node: "b@host", error: "timeout"}]})
    assert LazyHTML.text(page) =~ "Partial: b@host timed out after 5 s."
    assert LazyHTML.text(page) =~ "No errors on the nodes that answered."
  end
end
