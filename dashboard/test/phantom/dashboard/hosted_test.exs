defmodule Phantom.Dashboard.HostedTest do
  # Not async: starts nodes, which every node picker lists.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn

  alias Phantom.Dashboard.Assets
  alias Phantom.Dashboard.HostedAssets
  alias Phantom.DashboardTest.Peer
  alias Phoenix.LiveDashboard

  @endpoint Phantom.DashboardTest.Endpoint

  # LiveDashboard's own forms have no id.
  setup do
    Application.put_env(:phoenix_live_view, :test_warnings, missing_form_id: :ignore)
    on_exit(fn -> Application.delete_env(:phoenix_live_view, :test_warnings) end)
  end

  defp open(path \\ "/hosting/pages/sample") do
    {:ok, view, _html} = live(build_conn(), path)
    view
  end

  defp names(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#table tbody td:last-child")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "the sidebar" do
    test "lists the application's LiveDashboard pages beside the dashboard's own" do
      view = open("/hosting")
      assert has_element?(view, "nav h2", "LiveDashboard")
      assert has_element?(view, "nav a[href='/hosting/pages/sample']", "Sample")
      assert has_element?(view, "nav a[data-phx-link=patch]", "Overview")

      view = open()
      assert has_element?(view, "nav a[aria-current=page]", "Sample")
      assert has_element?(view, "nav a[href='/hosting/pages/plain']", "Plain")
      assert has_element?(view, "nav a[href='/hosting/overview']", "Overview")
    end

    # Each kind of page has a script of its own.
    test "loads the page anew between the two kinds of page" do
      refute has_element?(open("/hosting"), "nav a[data-phx-link]", "Sample")
      refute has_element?(open(), "nav a[data-phx-link]", "Overview")
      assert has_element?(open(), "nav a[data-phx-link=redirect]", "Plain")
    end

    test "has none where the router lists none" do
      refute has_element?(open("/runtime"), "nav h2", "LiveDashboard")
      assert_error_sent 404, fn -> get(build_conn(), "/runtime/pages") end
    end

    test "says why a page can't be shown, and leaves out one that skips itself" do
      view = open("/hosting")
      assert has_element?(view, "nav button[popovertarget='unavailable-pages/off']", "Off")

      assert has_element?(
               view,
               "[id='unavailable-pages/unset'][popover] a[href='https://example.com/setup']"
             )

      refute has_element?(view, "nav [href*=skipped]")
    end

    # On a narrow screen only the pages that can't be shown are listed below the
    # picker. The link in one's popover doesn't make it a page that can.
    test "keeps such a page on a narrow screen when it links to more about it" do
      css = build_conn() |> get(Assets.css_path("/hosting")) |> response(200)
      assert css =~ ".sidebar li:has(> a) {"
      refute css =~ "li:has(a)"
      assert open("/hosting") |> has_element?("nav li > [popover] a", "More about it")
    end

    test "opens pages of both kinds from the narrow screen's picker" do
      view = open("/hosting")
      view |> element("#page-picker") |> render_change(%{"page" => "pages/sample"})
      assert_redirect(view, "/hosting/pages/sample")

      view = open()
      view |> element("#page-picker") |> render_change(%{"page" => "system"})
      assert_redirect(view, "/hosting/system")
    end
  end

  describe "a LiveDashboard page" do
    test "renders with its session, node and params" do
      view = open("/hosting/pages/sample?search=an")
      assert has_element?(view, "header h1", "Sample")
      assert has_element?(view, "#session", "Sample on #{node()}, 3 pages")
      assert has_element?(view, "#mounted", "sample")
      assert has_element?(view, "#params", "sample an an")
      assert names(view) == ["banana"]
      assert page_title(view) =~ "Sample"
    end

    test "gets to offer destructive actions only when the router allows them" do
      assert has_element?(open(), "#kill", "false")
      assert has_element?(open("/orgs/acme/hosting/pages/sample"), "#kill", "true")
    end

    test "gets its own events and messages, whatever their names" do
      view = open()

      for event <- ~w[refresh open_page select_node show tell],
          do: view |> element(".hosted button[phx-click=#{event}]") |> render_click()

      assert has_element?(view, "#events", "told show select_node open_page refresh")
    end

    test "is refreshed by the button only" do
      view = open()
      assert has_element?(view, "#refreshed", "0, tick 0")
      view |> element("header button", "Refresh") |> render_click()
      assert has_element?(view, "#refreshed", "1, tick 1")
    end

    # The router mounts LiveDashboard too, whose path these would have otherwise.
    test "keeps its links and searches in the dashboard" do
      view = open()
      view |> element("#table th a", "Number") |> render_click()
      assert_patch(view)
      assert names(view) == ~w[apple banana cherry]

      view |> element("#table form[phx-change=search]") |> render_change(%{"search" => "err"})
      assert "/hosting/pages/sample?" <> _ = assert_patch(view)
      assert names(view) == ["cherry"]

      view |> element("a", "Second") |> render_click()
      assert "/hosting/pages/sample?nav=second" = assert_patch(view)
    end

    test "opens LiveDashboard's details of a process, and closes them" do
      view = open()
      view |> element("#info") |> render_click()
      assert "/hosting/pages/sample?info=PID" <> _ = assert_patch(view)
      assert has_element?(view, "#modal", "Current function")
      refute has_element?(view, "#modal button", "Kill process")

      view |> element("#modal-close") |> render_click()
      assert_patch(view)
      refute has_element?(view, "#modal")
    end

    test "needs only render/1 and menu_link/2, and has no Refresh when it updates itself" do
      view = open("/hosting/pages/plain")
      assert has_element?(view, "#plain", "Plain")
      send(view.pid, :a_message_it_ignores)
      assert has_element?(view, "#plain", "Plain")
      refute has_element?(view, "header button", "Refresh")
    end

    test "says why it can't be shown when opened by its address" do
      view = open("/hosting/pages/off")
      assert has_element?(view, "[role=alert]", "can't be shown")
      refute has_element?(view, "#plain")
    end

    test "leaves out what it can't show, but not the pickers, when it skips itself" do
      view = open("/hosting/pages/skipped")
      assert has_element?(view, "[role=alert]", "can't be shown")

      # Nothing reaches a page that never mounted.
      for {event, params} <- [
            {"runtime_refresh", %{}},
            {"show_info", %{"info" => "PID<0.1.0>"}},
            {"its_own", %{}}
          ],
          do: render_hook(view, event, params)

      send(view.pid, :a_message)
      assert has_element?(view, "[role=alert]", "can't be shown")

      view |> element("#hosted-nodes") |> render_change(%{"node" => to_string(node())})
      assert_redirect(view, "/hosting/pages/skipped")
    end

    test "ignores details of something it doesn't know, and a page there isn't" do
      view = open("/hosting/pages/sample?info=bogus")
      assert has_element?(view, "#session")
      refute has_element?(view, "#modal")

      for path <- ["/hosting", "/hosting/pages/sample"], page <- ["pages/nope", "nope"] do
        view = open(path)
        assert render_hook(view, "runtime_open_page", %{"page" => page}) =~ "Runtime Dashboard"
      end
    end

    test "is a 404 when the router doesn't list it" do
      assert_error_sent 404, fn -> get(build_conn(), "/hosting/pages/nope") end
    end

    test "is one that LiveDashboard ships" do
      view = open("/hosting/pages/ets")
      assert has_element?(view, "nav a[aria-current=page]", "ETS")
      assert has_element?(view, "#ets-table td", "code_server")
    end

    test "works under the endpoint's own path and the scope's params" do
      conn =
        dispatch(
          build_conn(),
          Phantom.DashboardTest.PrefixedEndpoint,
          :get,
          "/orgs/acme/hosting/pages/sample"
        )

      html = conn |> html_response(200) |> LazyHTML.from_document()
      [href | _] = html |> LazyHTML.query("#table th a") |> LazyHTML.attribute("href")
      assert href =~ ~r{^/app/orgs/acme/hosting/pages/sample\?}
      assert LazyHTML.query(html, "nav a[href='/app/orgs/acme/hosting/overview']") != []
    end
  end

  describe "the node picker" do
    test "shows the page of another node, and keeps the node from page to page" do
      {peer, other} = Peer.start(:dashboard_hosted)
      on_exit(fn -> Peer.stop(peer, other) end)
      path = "/hosting/pages/#{URI.encode_www_form(to_string(other))}/sample"

      view = open()
      refute has_element?(view, "#hosted-nodes option[value=all]")
      view |> element("#hosted-nodes") |> render_change(%{"node" => to_string(other)})
      assert_redirect(view, path)

      view = open(path)
      assert has_element?(view, "#hosted-nodes option[selected][value='#{other}']")
      assert has_element?(view, "#session", "Sample on #{other}")
      assert has_element?(view, "#mounted", "sample #{other}")
      assert has_element?(view, "#table th a[href^='#{path}?']")

      assert has_element?(
               view,
               "nav a[href='/hosting/system?node=#{URI.encode_www_form(to_string(other))}']"
             )

      assert has_element?(
               open("/hosting/system?node=#{other}"),
               "nav a[href='#{path}']",
               "Sample"
             )
    end

    test "takes a node that isn't text as none picked" do
      view = open("/hosting/pages/sample?runtime_dashboard_node[a]=b")
      assert has_element?(view, "#session", "Sample on #{node()}")
      assert has_element?(view, "#mounted", ~r/^\s*sample\s*$/)

      assert render_hook(view, "runtime_select_node", %{"node" => %{"a" => "b"}}) =~ "Sample on"
    end

    test "leaves the host's own node param to the page" do
      view = open("/hosting/pages/sample?node=theirs")
      assert has_element?(view, "#session", "Sample on #{node()}")
      assert has_element?(view, "#mounted", "sample theirs")
      assert has_element?(view, "nav a[href='/hosting/overview']")
    end

    test "says when the node isn't connected any more" do
      view = open("/hosting/pages/gone%40127.0.0.1/sample")
      assert has_element?(view, "[role=alert]", "gone@127.0.0.1: not connected")
      assert has_element?(view, "#hosted-nodes option[selected][value='gone@127.0.0.1']")
      refute has_element?(view, "#session")
    end

    test "says when the node doesn't answer" do
      {os_pid, stuck} = Peer.start_stuck(:dashboard_hosted_stuck)
      on_exit(fn -> Peer.kill(os_pid, stuck) end)

      view = open("/hosting/pages/#{URI.encode_www_form(to_string(stuck))}/sample")
      assert has_element?(view, "[role=alert]", "#{stuck} didn't answer")
      refute has_element?(view, "#session")
    end
  end

  describe "the document" do
    defp document(path),
      do: build_conn() |> get(path) |> html_response(200) |> LazyHTML.from_document()

    defp attributes(document, tag, name),
      do: document |> LazyHTML.query(tag) |> LazyHTML.attribute(name)

    test "has LiveDashboard's stylesheet and script in place of the dashboard's script" do
      document = document("/hosting/pages/sample")

      assert ["/hosting/pages-head-" <> _, "/hosting/pages-js-" <> _] =
               attributes(document, "script[src]", "src")

      assert ["/hosting/pages-css-" <> _, "/hosting/css-" <> _] =
               attributes(document, "link[rel=stylesheet]", "href")

      assert attributes(document, "html", "phx-socket") == ["/live"]
    end

    test "has what the application's hook adds to the head, with the nonces" do
      document = document("/nonce/hosting/pages/sample")

      assert document |> LazyHTML.query("head script#custom-hooks") |> LazyHTML.attribute("nonce") ==
               ["for-script"]

      assert attributes(document, "head script", "nonce") == List.duplicate("for-script", 3)

      assert attributes(document, "link[rel=stylesheet]", "nonce") ==
               List.duplicate("for-style", 2)

      # It registers its hooks with what the first script defines.
      assert document |> LazyHTML.query("head > *") |> LazyHTML.attribute("src") |> hd() =~
               "/pages-head-"
    end

    test "is guarded by the host's pipeline and :on_mount" do
      assert build_conn() |> get("/staff/runtime/pages/sample") |> response(403)
      staff = &init_test_session(build_conn(), %{"staff" => &1})
      assert {:ok, _view, _html} = live(staff.("yes"), "/staff/runtime/pages/sample")

      assert {:error, {:redirect, %{to: "/login"}}} =
               live(staff.("until_connected"), "/staff/runtime/pages/sample")
    end
  end

  describe "assets" do
    test "are LiveDashboard's, with its stylesheet in a layer that the dashboard's wins over" do
      css = build_conn() |> get(HostedAssets.path("/hosting", :css))
      assert response_content_type(css, :css)
      assert "@layer before-livedashboard, livedashboard;" <> _ = response(css, 200)
      refute response(css, 200) =~ "\uFEFF"

      js = build_conn() |> get(HostedAssets.path("/hosting", :js))

      assert js.resp_body ==
               get(build_conn(), "/dashboard/js-#{LiveDashboard.Assets.current_hash(:js)}").resp_body

      head = build_conn() |> get(HostedAssets.path("/hosting", :head))
      assert response(head, 200) =~ "registerCustomHooks"
    end

    test "are cached for good under the hash of their contents only" do
      for asset <- [:css, :js, :head] do
        path = HostedAssets.path("/hosting", asset)

        assert ["private, max-age=31536000, immutable"] =
                 build_conn() |> get(path) |> get_resp_header("cache-control")

        stale = String.replace(path, ~r/[0-9a-f]+$/, "0")
        assert ["no-store"] = build_conn() |> get(stale) |> get_resp_header("cache-control")
      end
    end
  end

  test "an :additional_pages that isn't a list of pages doesn't compile" do
    for pages <- ["[MyApp.Page]", "[{\"page\", MyApp.Page}]", "MyApp.Page"] do
      assert_raise ArgumentError, ~r/:additional_pages must be a keyword list/, fn ->
        Code.eval_string("""
        defmodule Phantom.Dashboard.HostedTest.Typo do
          use Phoenix.Router, helpers: false
          import Phantom.Dashboard.Router
          runtime_dashboard "/runtime", additional_pages: #{pages}
        end
        """)
      end
    end
  end
end
