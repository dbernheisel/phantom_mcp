defmodule Phantom.DashboardTest.CustomHooks do
  # Registers a LiveDashboard page's JavaScript hooks, as PageBuilder documents.
  import Phoenix.Component

  alias Phoenix.LiveDashboard.PageBuilder

  def on_mount(:default, _params, _session, socket),
    do: {:cont, PageBuilder.register_after_opening_head_tag(socket, &head/1)}

  defp head(assigns) do
    ~H"""
    <script id="custom-hooks" nonce={@csp_nonces.script}>
      window.LiveDashboard.registerCustomHooks({})
    </script>
    """
  end
end
