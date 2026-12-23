defmodule Phantom.Dashboard.ErrorsTest do
  # Not async: a buffer keeps what any other test logs as an error.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Errors
  alias Phantom.DashboardTest.PageLive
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
          took_ms: 5_000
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
