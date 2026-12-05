defmodule Phantom.Webhook.Client do
  @moduledoc """
  The HTTP client `Phantom.Webhook` posts with.

  Phantom comes with `Phantom.Webhook.Client.Mint`, the default. Set your own
  with:

      config :phantom_mcp, :webhook_client, MyApp.WebhookClient

  `Phantom.Webhook` checks the URL before it calls the client, and gives the
  client the address it checked. The URL comes from a client of the server,
  so a client module must keep the rest of what `Phantom.Webhook` promises:

    * connect to `address`, without resolving the URL's host again
    * send the URL's host in the `Host` header and TLS SNI, and check the
      certificate against it
    * don't follow redirects
    * return `{:error, {:status, status}}` for an answer that isn't 2xx,
      without reading its body, and read at most `:max_body_bytes` of a 2xx
      answer's body
    * open a new connection for every post
  """

  @type headers :: [{String.t(), String.t()}]

  @doc """
  POST `body` to `uri` at `address` and wait for the answer.

  `headers` has the content type and the caller's headers. `opts` has
  `:timeout`, the milliseconds to connect and again to answer, and
  `:max_body_bytes`, where `0` means the body isn't read and the answer's
  `body` is `nil`.
  """
  @callback post(URI.t(), :inet.ip_address(), headers(), iodata(), Keyword.t()) ::
              Phantom.Webhook.result()
end
