defmodule Phantom.Dashboard.OSTest do
  # Not async: os_mon registers one set of processes per node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.OS
  alias Phantom.DashboardTest.PageLive
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)
  @gb 1024 ** 3

  defp open do
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: %{"page" => OS})
    render_async(view, @timeout)
    view
  end

  test "says how to add os_mon when it isn't running" do
    view = open()
    assert has_element?(view, "header", "os_mon isn't running")
    assert has_element?(view, ".notes", "Add :os_mon to extra_applications in mix.exs")
    refute has_element?(view, "dl")
  end

  test "reads the machine while os_mon runs" do
    Mix.ensure_application!(:os_mon)
    capture_log(fn -> {:ok, _} = Application.ensure_all_started(:os_mon) end)

    on_exit(fn ->
      capture_log(fn -> for app <- [:os_mon, :sasl], do: Application.stop(app) end)
    end)

    view = open()
    assert has_element?(view, "header", "os_mon running")
    assert has_element?(view, "dt", "CPU use (2 samples, 20 ms)")
    assert has_element?(view, "dd", ~r/GB of [\d.]+ [GT]B/)
    refute has_element?(view, ".notes", "extra_applications")
  end

  defp render_row(fields) do
    row =
      Map.merge(
        %{
          node: "a@host",
          cpu_percent: 23.5,
          load_1m: 0.42,
          load_5m: 0.51,
          load_15m: 0.48,
          memory: %{total_bytes: 16 * @gb, available_bytes: 10 * @gb, free_bytes: 2 * @gb},
          swap: %{total_bytes: 2 * @gb, free_bytes: 2 * @gb},
          disk_count: 1,
          disks: [%{mounted_on: "/", total_bytes: 460 * @gb, used_percent: 61}]
        },
        fields
      )

    result = %{
      rows: [row],
      total: 1,
      truncated: false,
      notes: [],
      errors: [],
      read_at: DateTime.utc_now(),
      took_ms: 10
    }

    (&OS.render/1)
    |> render_component(%{
      id: "os",
      myself: %Phoenix.LiveComponent.CID{cid: 1},
      picker_target: nil,
      nodes: ["a@host"],
      selected: "a@host",
      runtime_opts: [],
      sort: {"used", :desc},
      os: AsyncResult.ok(result)
    })
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("dd, td")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  test "shows CPU, memory and swap in use, and each disk" do
    assert render_row(%{}) == [
             "0.42 / 0.51 / 0.48",
             "23.5%",
             "6.0 GB of 16.0 GB",
             "0 B of 2.0 GB",
             "/",
             "460.0 GB",
             "61%"
           ]
  end

  test "says what the machine doesn't report" do
    missing = %{
      cpu_percent: nil,
      load_1m: nil,
      load_5m: nil,
      load_15m: nil,
      memory: nil,
      swap: nil,
      disk_count: nil,
      disks: []
    }

    assert ["not reported", "not reported", "not reported", "not reported"] = render_row(missing)

    # Where the OS doesn't report what's available, what's free is the closest.
    free_only = %{total_bytes: 16 * @gb, available_bytes: nil, free_bytes: 2 * @gb}
    assert "14.0 GB of 16.0 GB" in render_row(%{memory: free_only})
  end
end
