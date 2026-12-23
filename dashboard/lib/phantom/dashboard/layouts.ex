defmodule Phantom.Dashboard.Layouts do
  @moduledoc false
  use Phoenix.Component

  alias Phantom.Dashboard.Assets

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
