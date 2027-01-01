defmodule Phantom.Dashboard.Router do
  @moduledoc """
  Mounts the Runtime Dashboard in a Phoenix router.

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        import Phantom.Dashboard.Router

        scope "/admin" do
          pipe_through [:browser, :require_staff]

          runtime_dashboard "/runtime", on_mount: {MyAppWeb.UserAuth, :require_staff}
        end
      end

  > #### Your router must decide who may open it {: .error}
  >
  > The dashboard has no login of its own, and shows the inside of a running
  > node to anyone who reaches it. Put it behind a pipeline that checks who's
  > asking, and give `:on_mount` a hook that checks it too: the pipeline runs
  > when the page loads, but not when its websocket connects again later, such
  > as after that person has signed out.
  """

  alias Phantom.Dashboard.HostedPages

  @options [
    :on_mount,
    :csp_nonce_assign_key,
    additional_pages: [],
    allow_destructive_actions: false,
    live_session_name: :runtime_dashboard,
    live_socket_path: "/live",
    runtime_opts: [],
    tracing: false
  ]

  @doc """
  Mounts the Runtime Dashboard at `path`.

  The pipeline needs `:fetch_session` and `:protect_from_forgery`, which
  Phoenix's `:browser` has.

  ## Options

  - `:on_mount` - the `Phoenix.LiveView.on_mount/1` hooks to run before the
    dashboard mounts, as `Phoenix.LiveView.Router.live_session/3` takes them.
  - `:csp_nonce_assign_key` - the key in `conn.assigns` of the nonce that your
    content security policy allows, for the dashboard's style and script. Or a
    map with a key for each: `%{style: :style_nonce, script: :script_nonce}`.
    Default: none.
  - `:live_session_name` - the name of its `live_session`. Default
    `:runtime_dashboard`. Give each its own to mount more than one. A router
    with path helpers names the dashboard's after it, such as
    `runtime_dashboard_path`.
  - `:live_socket_path` - where your endpoint mounts `Phoenix.LiveView.Socket`.
    Default `"/live"`. Leave out the endpoint's own path, from its `:url`.
  - `:runtime_opts` - the options of `Phantom.Tools.Runtime` that the pages read
    with, such as `[timeout: 2_000, env_keys: ["RELEASE_NAME"]]`. They're kept
    in the page's signed session, which its viewer can decode, so never put a
    secret or a function in them. Default: none.
  - `:tracing` - whether Trace and Call latency can trace your nodes. A trace
    costs the node it runs on some work, and whoever may open the dashboard can
    start one. Default: `false`.
  - `:additional_pages` - pages made for LiveDashboard to show beside the
    dashboard's own, as `Phoenix.LiveDashboard.Router.live_dashboard/2` takes
    them: `[checkouts: MyAppWeb.CheckoutsPage]`, or
    `[checkouts: {MyAppWeb.CheckoutsPage, opts}]`. They need
    `phoenix_live_dashboard` in your application. Default: none.
  - `:allow_destructive_actions` - whether those pages may offer actions that
    change something, as in `live_dashboard/2`. It also lets LiveDashboard's
    details of a process, which such a page can open, kill that process. The
    dashboard's own pages never change anything. Default: `false`.
  """
  defmacro runtime_dashboard(path, opts \\ []) do
    # Naming a hook here doesn't need it compiled before the router.
    opts = Macro.prewalk(opts, &expand_alias(&1, __CALLER__))

    quote bind_quoted: [path: path, opts: opts] do
      {session_name, session_opts, hosted_session_opts} =
        Phantom.Dashboard.Router.__options__(opts)

      scope path, alias: false, as: false do
        import Phoenix.LiveView.Router, only: [live: 4, live_session: 3]

        # The params' long names keep them apart from the host's own.
        get "/css-:runtime_dashboard_hash", Phantom.Dashboard.Assets, :css, as: nil
        get "/js-:runtime_dashboard_hash", Phantom.Dashboard.Assets, :js, as: nil
        get "/pele-:runtime_dashboard_hash", Phantom.Dashboard.Assets, :pele, as: nil

        # In a session of its own, since its pages need LiveDashboard's script.
        if hosted_session_opts do
          get "/pages-css-:runtime_dashboard_hash", Phantom.Dashboard.HostedAssets, :css, as: nil

          get "/pages-head-:runtime_dashboard_hash", Phantom.Dashboard.HostedAssets, :head,
            as: nil

          get "/pages-js-:runtime_dashboard_hash", Phantom.Dashboard.HostedAssets, :js, as: nil

          live_session :"#{session_name}_hosted", hosted_session_opts do
            live "/pages/:runtime_dashboard_page", Phantom.Dashboard.HostedLive, :page, as: nil

            live "/pages/:runtime_dashboard_node/:runtime_dashboard_page",
                 Phantom.Dashboard.HostedLive,
                 :page,
                 as: nil
          end
        end

        live_session session_name, session_opts do
          live "/", Phantom.Dashboard.Live, :home, as: session_name
          live "/:runtime_dashboard_page", Phantom.Dashboard.Live, :page, as: session_name
        end
      end
    end
  end

  defp expand_alias({:__aliases__, _, _} = alias, env),
    do: Macro.expand(alias, %{env | function: {:runtime_dashboard, 2}})

  defp expand_alias(other, _env), do: other

  @doc false
  def __options__(opts) do
    opts = Keyword.validate!(opts, @options)
    pages = HostedPages.normalize!(opts[:additional_pages])

    session_args = [
      opts[:live_socket_path],
      nonce_keys(opts[:csp_nonce_assign_key]),
      opts[:runtime_opts],
      pages,
      opts[:allow_destructive_actions],
      opts[:tracing]
    ]

    [own, hosted] =
      for {kind, layout} <- [own: :root, hosted: :hosted_root] do
        [
          session: {__MODULE__, :__session__, [kind | session_args]},
          root_layout: {Phantom.Dashboard.Layouts, layout},
          on_mount: List.wrap(opts[:on_mount])
        ]
      end

    {opts[:live_session_name], own, if(pages != [], do: hosted)}
  end

  defp nonce_keys(%{} = keys), do: %{style: keys[:style], script: keys[:script]}
  defp nonce_keys(key) when is_atom(key), do: %{style: key, script: key}

  @doc false
  # The paths of the dashboard and of its socket, as the browser sees them: with
  # the endpoint's own path, and for the dashboard, its scope's params filled in.
  # The dashboard's is empty at the root, since a link to `//page` is another host.
  def __session__(
        conn,
        kind,
        live_socket_path,
        nonce_keys,
        runtime_opts,
        pages,
        destructive?,
        tracing?
      ) do
    mounted_at = Enum.drop(conn.path_info, -page_depth(kind, conn.path_params))

    %{
      "base_path" => Enum.map_join(conn.script_name ++ mounted_at, &"/#{&1}"),
      "live_socket_path" => conn.private.phoenix_endpoint.path(live_socket_path),
      "csp_nonces" => Map.new(nonce_keys, fn {tag, key} -> {tag, conn.assigns[key]} end),
      "runtime_opts" => runtime_opts,
      "additional_pages" => HostedPages.init(pages),
      "allow_destructive_actions" => destructive?,
      "tracing" => tracing?
    }
  end

  # How many of the path's segments name the page.
  defp page_depth(:own, %{"runtime_dashboard_page" => _page}), do: 1
  defp page_depth(:own, _path_params), do: 0
  defp page_depth(:hosted, %{"runtime_dashboard_node" => _node}), do: 3
  defp page_depth(:hosted, _path_params), do: 2
end
