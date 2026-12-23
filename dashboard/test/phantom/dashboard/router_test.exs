defmodule Phantom.Dashboard.RouterTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn

  @endpoint Phantom.DashboardTest.Endpoint

  defp staff(value), do: init_test_session(build_conn(), %{"staff" => value})

  # The paths of the page's stylesheet, script and sidebar links.
  defp paths(html) do
    document = LazyHTML.from_document(html)

    %{
      css: document |> LazyHTML.query("link[rel=stylesheet]") |> LazyHTML.attribute("href"),
      js: document |> LazyHTML.query("script") |> LazyHTML.attribute("src"),
      links: document |> LazyHTML.query("nav a") |> LazyHTML.attribute("href")
    }
  end

  defp socket_path(conn) do
    conn
    |> html_response(200)
    |> LazyHTML.from_document()
    |> LazyHTML.query("html")
    |> LazyHTML.attribute("data-live-socket")
  end

  test "mounts at the path given" do
    assert {:ok, _view, html} = live(build_conn(), "/runtime")
    assert %{css: ["/runtime/css-" <> _], js: ["/runtime/js-" <> _], links: links} = paths(html)
    assert "/runtime/overview" in links
  end

  test "keeps its paths on a page of its own" do
    assert {:ok, _view, html} = live(build_conn(), "/runtime/overview")
    assert %{css: ["/runtime/css-" <> _], links: ["/runtime/overview" | _]} = paths(html)
  end

  test "mounts at the root of a host" do
    for path <- ["/", "/overview"] do
      conn = get(%{build_conn() | host: "runtime.example.com"}, path)

      assert %{css: ["/css-" <> _], js: ["/js-" <> _], links: ["/overview" | _]} =
               conn |> html_response(200) |> paths()
    end
  end

  test "fills in the params of the scope it's in" do
    assert {:ok, _view, html} = live(build_conn(), "/orgs/acme/runtime")
    assert %{css: ["/orgs/acme/runtime/css-" <> _], links: links} = paths(html)
    assert "/orgs/acme/runtime/overview" in links
  end

  test "connects to the :live_socket_path" do
    assert build_conn() |> get("/runtime") |> socket_path() == ["/live"]
    assert build_conn() |> get("/orgs/acme/runtime") |> socket_path() == ["/other/live"]
  end

  test "is under the endpoint's own path, and so is its socket" do
    conn = dispatch(build_conn(), Phantom.DashboardTest.PrefixedEndpoint, :get, "/runtime")

    assert %{css: ["/app/runtime/css-" <> _], js: ["/app/runtime/js-" <> _], links: links} =
             conn |> html_response(200) |> paths()

    assert "/app/runtime/overview" in links
    assert socket_path(conn) == ["/app/live"]
  end

  test "names its path helpers after its live session, and takes none for its assets" do
    routes = Phoenix.Router.routes(Phantom.DashboardTest.HelpersRouter)

    assert [
             {"/other", "other_dashboard"},
             {"/other/:page", "other_dashboard"},
             {"/other/css-:hash", nil},
             {"/other/js-:hash", nil},
             {"/runtime", "runtime_dashboard"},
             {"/runtime/:page", "runtime_dashboard"},
             {"/runtime/css-:hash", nil},
             {"/runtime/js-:hash", nil}
           ] = routes |> Enum.map(&{&1.path, &1.helper}) |> Enum.sort()
  end

  test "puts the nonces named by :csp_nonce_assign_key on its style and script" do
    nonces = fn path ->
      document = build_conn() |> get(path) |> html_response(200) |> LazyHTML.from_document()

      for tag <- ["link[rel=stylesheet]", "script"],
          do: document |> LazyHTML.query(tag) |> LazyHTML.attribute("nonce")
    end

    assert nonces.("/nonce/one") == [["for-script"], ["for-script"]]
    assert nonces.("/nonce/each") == [["for-style"], ["for-script"]]
    assert nonces.("/runtime") == [[], []]
  end

  test "the host's pipeline guards every route" do
    assert build_conn() |> get("/staff/runtime") |> response(403)
    assert build_conn() |> get("/staff/runtime/overview") |> response(403)
    assert build_conn() |> get("/staff/runtime/js-0") |> response(403)
    assert "yes" |> staff() |> get("/staff/runtime") |> html_response(200)
  end

  test "the host's :on_mount guards the websocket" do
    assert {:ok, _view, _html} = live(staff("yes"), "/staff/runtime")

    assert {:error, {:redirect, %{to: "/login"}}} =
             live(staff("until_connected"), "/staff/runtime")
  end

  test "an unknown option doesn't compile" do
    # In an environment of its own, without this module's Phoenix.ConnTest.get/3.
    assert_raise ArgumentError, ~r/unknown keys \[:on_mounted\]/, fn ->
      Code.eval_string("""
      defmodule Phantom.Dashboard.RouterTest.Typo do
        use Phoenix.Router, helpers: false
        import Phantom.Dashboard.Router
        runtime_dashboard "/runtime", on_mounted: MyAppWeb.UserAuth
      end
      """)
    end
  end

  describe "assets" do
    test "run the application's own Phoenix and LiveView" do
      script = build_conn() |> get("/runtime/js-0") |> response(200)

      for app <- [:phoenix, :phoenix_live_view] do
        installed = Application.app_dir(app, "priv/static/#{app}.min.js")
        assert script =~ File.read!(installed)
      end
    end

    test "are cached for good under the hash of their contents only" do
      html = build_conn() |> get("/runtime") |> html_response(200)
      %{css: [css], js: [js]} = paths(html)

      for {path, type} <- [{css, "text/css"}, {js, "text/javascript"}] do
        conn = get(build_conn(), path)
        assert response(conn, 200) != ""
        assert response_content_type(conn, if(type == "text/css", do: :css, else: :javascript))
        assert get_resp_header(conn, "cache-control") == ["private, max-age=31536000, immutable"]
      end

      # Another node's hash, in the middle of a rolling deploy.
      conn = get(build_conn(), "/runtime/css-0")
      assert response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end
  end
end
