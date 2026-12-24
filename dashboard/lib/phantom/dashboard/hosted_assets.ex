defmodule Phantom.Dashboard.HostedAssets do
  @moduledoc false
  # Serves LiveDashboard's own stylesheet and script, for the pages made for it.

  import Plug.Conn

  alias Phantom.Dashboard.Assets, as: PageAssets
  alias Phoenix.LiveDashboard.Assets

  @compile {:no_warn_undefined, [Assets]}

  # Pages register hooks with this from the head, before LiveDashboard's script.
  @head """
  window.LiveDashboard = {
    customHooks: {},
    registerCustomHooks(hooks) {
      this.customHooks = { ...this.customHooks, ...hooks };
    },
  };
  """

  def path(base_path, asset), do: "#{base_path}/pages-#{asset}-#{hash(asset)}"

  defp hash(:head), do: @head |> :erlang.md5() |> Base.encode16(case: :lower)
  defp hash(asset), do: Assets.current_hash(asset)

  def init(asset) when asset in [:css, :head, :js], do: asset

  def call(conn, asset) do
    conn
    |> register_before_send(&put_resp_header(&1, "cache-control", cache_control(&1, asset)))
    |> serve(asset)
  end

  defp serve(conn, :head) do
    conn
    |> put_resp_content_type("text/javascript")
    |> put_private(:plug_skip_csrf_protection, true)
    |> send_resp(200, @head)
    |> halt()
  end

  defp serve(conn, :js), do: Assets.call(conn, :js)

  # In a layer, which the dashboard's own rules win over.
  defp serve(conn, :css) do
    conn
    |> register_before_send(&%{&1 | resp_body: in_layer(&1.resp_body)})
    |> Assets.call(:css)
  end

  defp cache_control(conn, asset),
    do: PageAssets.cache_control(conn.path_params["runtime_dashboard_hash"], hash(asset))

  defp in_layer(css) do
    css = css |> IO.iodata_to_binary() |> String.replace_prefix("\uFEFF", "")
    ["@layer before-livedashboard, livedashboard;\n@layer livedashboard {\n", css, "\n}\n"]
  end
end
