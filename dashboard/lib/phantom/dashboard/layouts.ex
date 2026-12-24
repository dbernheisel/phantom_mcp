defmodule Phantom.Dashboard.Layouts do
  @moduledoc false
  use Phoenix.Component

  alias Phantom.Dashboard.Assets
  alias Phantom.Dashboard.HostedAssets

  # For the application's LiveDashboard pages: LiveDashboard's stylesheet and
  # script too, and what a page adds to the head.
  def hosted_root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" phx-socket={@runtime_dashboard.live_socket_path}>
      <head>
        <script
          nonce={@csp_nonces.script}
          src={HostedAssets.path(@runtime_dashboard.base_path, :head)}
        >
        </script>
        {head_tags(assigns, :after_opening_head_tag)}
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <.live_title suffix=" · Runtime Dashboard">{@page_title}</.live_title>
        <link
          rel="stylesheet"
          nonce={@csp_nonces.style}
          href={HostedAssets.path(@runtime_dashboard.base_path, :css)}
        />
        <link
          rel="stylesheet"
          nonce={@csp_nonces.style}
          href={Assets.css_path(@runtime_dashboard.base_path)}
        />
        <script
          defer
          nonce={@csp_nonces.script}
          src={HostedAssets.path(@runtime_dashboard.base_path, :js)}
        >
        </script>
        {head_tags(assigns, :before_closing_head_tag)}
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end

  # As PageBuilder.register_after_opening_head_tag/2 and its sibling keep them.
  defp head_tags(assigns, key) do
    assigns = assign(assigns, :head_tags, assigns[key] || [])

    ~H"""
    <%= for tag <- @head_tags do %>
      {tag.(assigns)}
    <% end %>
    """
  end

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" data-live-socket={@live_socket_path}>
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <.live_title suffix=" · Runtime Dashboard">{@page_title}</.live_title>
        <link rel="stylesheet" nonce={@csp_nonces.style} href={Assets.css_path(@base_path)} />
        <script defer nonce={@csp_nonces.script} src={Assets.js_path(@base_path)}>
        </script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
