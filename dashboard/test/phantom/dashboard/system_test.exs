defmodule Phantom.Dashboard.SystemTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.DashboardTest.PageLive
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  defp open(runtime_opts) do
    session = %{"page" => Phantom.Dashboard.System, "runtime_opts" => runtime_opts}
    {:ok, view, _html} = live_isolated(build_conn(), PageLive, session: session)
    render_async(view, @timeout)
    view
  end

  test "lists every loaded application, and the versions" do
    view = open([])

    assert has_element?(view, "header", "#{length(Application.loaded_applications())} app")
    assert has_element?(view, "tr:has(td:first-child code)", "phoenix_live_view")
    assert has_element?(view, "tr td", to_string(Application.spec(:phoenix, :vsn)))
    assert has_element?(view, "dd", to_string(:erlang.system_info(:system_architecture)))
    assert has_element?(view, "dd", "#{System.otp_release()} / #{System.version()}")
  end

  test "shows only the environment variables named in :env_keys" do
    view = open([])
    assert has_element?(view, "dd", "none named in :env_keys")
    refute render(view) =~ System.fetch_env!("PATH")

    view = open(env_keys: ["HOME", "DASHBOARD_UNSET"])
    assert has_element?(view, "dd", "HOME=#{System.fetch_env!("HOME")}")
    assert has_element?(view, "dd", "DASHBOARD_UNSET isn't set")
  end

  test "the dashboard's router names them for the page" do
    {:ok, view, _html} = live(build_conn(), "/runtime/system")
    render_async(view, @timeout)
    assert has_element?(view, "#system dd", "DASHBOARD_TEST isn't set")
  end

  test "says how much of a list that was cut to fit it shows" do
    view = open(max_bytes: 1_000)
    count = length(Application.loaded_applications())
    assert has_element?(view, "header", ~r/\d+ of #{count} applications/)
    assert has_element?(view, ".notes", "Cut the applications to fit")
  end

  # The page of two nodes while their processes are counted.
  defp render_counting(counts) do
    app = %{name: "elixir", version: "1.20.2", description: "elixir", started: true}

    row = %{
      node: "a@host",
      system_architecture: "aarch64",
      otp_release: "29",
      elixir_version: "1.20.2",
      env: %{},
      application_count: 1,
      applications: [app]
    }

    result = %{
      rows: [row, %{row | node: "b@host", application_count: 90}],
      total: 2,
      truncated: true,
      notes: [],
      errors: [],
      read_at: DateTime.utc_now(),
      took_ms: 10
    }

    (&Phantom.Dashboard.System.render/1)
    |> render_component(%{
      id: "system",
      myself: %Phoenix.LiveComponent.CID{cid: 1},
      picker_target: nil,
      nodes: ["a@host", "b@host"],
      selected: "all",
      sort: nil,
      system: AsyncResult.ok(result),
      counts: counts
    })
    |> LazyHTML.from_fragment()
  end

  defp texts(page, selector) do
    page
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.split() |> Enum.join(" ")))
  end

  test "counts each node's applications while it shows more than one" do
    headings = AsyncResult.loading() |> render_counting() |> texts("h2")
    assert headings == ["a@host 1 application", "b@host 1 of 90 applications"]
  end

  test "lists the applications while it counts their processes" do
    page = render_counting(AsyncResult.loading())
    assert texts(page, "tbody td:first-child") == ["elixir", "elixir"]
    refute "Processes" in texts(page, "th")
    assert "Counting each application's processes…" in texts(page, "[role=status]")
    assert "Counting…" in texts(page, "header button")
    assert texts(page, "header button[phx-click=recount]") == []
  end

  test "keeps the counts from before when a count fails" do
    count = %{node: "a@host", key: "elixir", count: 4, memory: 2_048, message_queue_len: 0}

    counted =
      AsyncResult.ok(%{
        rows: [count],
        total: 1,
        notes: [],
        errors: [],
        read_at: DateTime.utc_now(),
        took_ms: 10
      })

    page = counted |> AsyncResult.failed({:exit, :killed}) |> render_counting()

    assert texts(page, "[role=alert]") == [
             "Couldn't count the processes. These are the counts from before."
           ]

    assert "2.0 KB" in texts(page, "td.num")
  end
end
