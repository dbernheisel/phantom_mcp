defmodule Phantom.Dashboard.Assets do
  @moduledoc false
  # Serves the dashboard's stylesheet and script, compiled into this module,
  # so the host has nothing to build or serve.

  import Plug.Conn

  css_path = Path.expand("../../../assets/app.css", __DIR__)
  js_path = Path.expand("../../../assets/app.js", __DIR__)

  library_paths =
    for app <- [:phoenix, :phoenix_live_view],
        do: Application.app_dir(app, ["priv", "static", "#{app}.min.js"])

  for path <- [css_path, js_path | library_paths], do: @external_resource(path)

  @css File.read!(css_path)
  @js Enum.map_join(library_paths ++ [js_path], "\n", &File.read!/1)

  @css_hash :md5 |> :crypto.hash(@css) |> Base.encode16(case: :lower)
  @js_hash :md5 |> :crypto.hash(@js) |> Base.encode16(case: :lower)

  def css_path(base_path), do: "#{base_path}/css-#{@css_hash}"
  def js_path(base_path), do: "#{base_path}/js-#{@js_hash}"

  def init(asset) when asset in [:css, :js], do: asset

  def call(conn, :css), do: serve(conn, @css, "text/css", @css_hash)
  def call(conn, :js), do: serve(conn, @js, "text/javascript", @js_hash)

  defp serve(conn, contents, type, hash) do
    conn
    |> put_resp_content_type(type)
    |> put_resp_header(
      "cache-control",
      cache_control(conn.path_params["runtime_dashboard_hash"], hash)
    )
    # Plug.CSRFProtection refuses to serve a script to a plain GET otherwise.
    |> put_private(:plug_skip_csrf_protection, true)
    |> send_resp(200, contents)
    |> halt()
  end

  # During a rolling deploy, a page from one version can ask a node that runs
  # another for its assets, which mustn't be kept under the wrong hash.
  defp cache_control(hash, hash), do: "private, max-age=31536000, immutable"
  defp cache_control(_asked, _hash), do: "no-store"
end
