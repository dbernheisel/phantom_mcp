defmodule Phantom.Dashboard.PageTest do
  # What every page shares. Not async: one test starts a node, which every node
  # picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard.Components
  alias Phantom.Dashboard.Page
  alias Phantom.DashboardTest.PageLive
  alias Phantom.DashboardTest.Peer
  alias Phoenix.LiveView.AsyncResult

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  doctest Page

  describe "each page" do
    for page <- [
          Phantom.Dashboard.Calls,
          Phantom.Dashboard.Clients,
          Phantom.Dashboard.Registry,
          Phantom.Dashboard.Overview,
          Phantom.Dashboard.System,
          Phantom.Dashboard.OS,
          Phantom.Dashboard.Processes,
          Phantom.Dashboard.ETS,
          Phantom.Dashboard.Ports,
          Phantom.Dashboard.Errors,
          Phantom.Dashboard.CallLatency,
          Phantom.Dashboard.Metrics,
          Phantom.Dashboard.Trace,
          Phantom.Dashboard.Phoenix,
          Phantom.Dashboard.DBPool,
          Phantom.Dashboard.DBStats,
          Phantom.Dashboard.Oban
        ] do
      test "#{inspect(page)} works alone in the host's own LiveView" do
        {:ok, view, _html} =
          live_isolated(build_conn(), PageLive, session: %{"page" => unquote(page)})

        render_async(view, @timeout)

        refute has_element?(view, "nav")
        refute has_element?(view, "#page [role=status]")
        assert has_element?(view, "#page-nodes option[selected][value='#{node()}']")
        assert has_element?(view, "#page header", ~r/(read|checked) at/)

        view |> element("#page-nodes") |> render_change(%{"node" => "all"})
        render_async(view, @timeout)
        assert has_element?(view, "#page-nodes option[selected][value=all]")
      end
    end
  end

  test "Refresh reads again, and lists the nodes connected since" do
    {:ok, view, _html} =
      live_isolated(build_conn(), PageLive,
        session: %{
          "page" => Phantom.Dashboard.System,
          "runtime_opts" => [env_keys: ["DASHBOARD_REFRESH"]]
        }
      )

    assert render_async(view, @timeout) =~ "DASHBOARD_REFRESH isn&#39;t set"

    System.put_env("DASHBOARD_REFRESH", "now set")
    on_exit(fn -> System.delete_env("DASHBOARD_REFRESH") end)
    {peer, other} = Peer.start(:dashboard_refresh)
    on_exit(fn -> Peer.stop(peer, other) end)
    refute has_element?(view, "option[value='#{other}']")

    view |> element("#page button", "Refresh") |> render_click()
    assert render_async(view, @timeout) =~ "DASHBOARD_REFRESH=now set"
    assert has_element?(view, "option[value='#{other}']")
  end

  describe "page/1" do
    defp render_page(result, attrs \\ %{}) do
      attrs =
        Map.merge(
          %{
            id: "page",
            title: "Page",
            nodes: ["a@host", "b@host"],
            selected: "all",
            picker_target: nil,
            myself: %Phoenix.LiveComponent.CID{cid: 1},
            result: result,
            meta: [],
            controls: [],
            inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "the rows" end}]
          },
          attrs
        )

      (&Components.page/1) |> render_component(attrs) |> LazyHTML.from_fragment()
    end

    defp result(fields) do
      Map.merge(
        %{
          rows: [%{}],
          total: 1,
          truncated: false,
          notes: [],
          errors: [],
          read_at: ~U[2026-12-23 14:02:11Z],
          took_ms: 5_003
        },
        Map.new(fields)
      )
    end

    defp text(page, selector), do: page |> LazyHTML.query(selector) |> LazyHTML.text()

    test "says when it was read" do
      page = render_page(AsyncResult.ok(result([])))
      assert text(page, "header") =~ "read at 14:02:11 UTC"
      assert text(page, "#page") =~ "the rows"
    end

    test "says that it's loading until it has read once" do
      page = render_page(AsyncResult.loading())
      assert text(page, "[role=status]") =~ "Loading…"
      assert text(page, "button") =~ "Refresh"
      refute text(page, "header") =~ "read at"
    end

    test "says what it's doing until it has read once, when that takes long" do
      attrs = %{loading: "This listens for 10 s."}
      page = render_page(AsyncResult.loading(), attrs)
      assert text(page, "[role=status] .doing") == "This listens for 10 s."

      page = render_page(AsyncResult.ok(result([])), attrs)
      refute text(page, "#page") =~ "This listens"
    end

    test "keeps the rows while it reads again" do
      page = render_page(AsyncResult.loading(AsyncResult.ok(result([]))))
      assert text(page, "#page") =~ "the rows"
      assert text(page, "button") =~ "Refreshing…"
      assert page |> LazyHTML.query("button") |> LazyHTML.attribute("phx-click") == []
    end

    test "says when it couldn't read, over what it read before" do
      failed = {:exit, :boom}
      page = render_page(AsyncResult.failed(AsyncResult.loading(), failed))
      assert text(page, "[role=alert]") =~ "Couldn't read the runtime"
      refute text(page, "#page") =~ "the rows"

      page = render_page(AsyncResult.failed(AsyncResult.ok(result([])), failed))
      assert text(page, "[role=alert]") =~ "Couldn't read the runtime"
      assert text(page, "#page") =~ "the rows"
    end

    test "says which nodes are missing, and that the rest is partial" do
      errors = [%{node: "b@host", error: "timeout"}]
      page = render_page(AsyncResult.ok(result(errors: errors)))
      assert text(page, "[role=alert]") =~ "Partial: b@host timed out after 5 s."

      # The other node answered, with no rows.
      page = render_page(AsyncResult.ok(result(errors: errors, rows: [])))
      assert text(page, "[role=alert]") =~ "Partial: b@host timed out after 5 s."

      alone = AsyncResult.ok(result(errors: errors, rows: []))
      page = render_page(alone, %{selected: "b@host"})
      refute text(page, "[role=alert]") =~ "Partial"
    end

    test "passes on the notes, such as what a cap left out" do
      page = render_page(AsyncResult.ok(result(notes: ["Showing 100 of 120 rows."])))
      assert text(page, ".notes") =~ "Showing 100 of 120 rows."
    end
  end
end
