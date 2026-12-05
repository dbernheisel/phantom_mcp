defmodule Phantom.Webhook do
  @moduledoc """
  POSTs to a URL a client gave the server, such as an A2A push notification
  config or an Events webhook subscription.

  The URL comes from a client, so Phantom checks it before every request: it
  must use `https`, and every address its host resolves to must be public, so
  a client can't make the server call into its own network. The request
  connects to the address that was checked, sending the URL's host in the
  `Host` header and TLS SNI, so a second DNS lookup can't point it elsewhere.
  It doesn't follow redirects, reads at most `:max_body_bytes` of an answer,
  and opens a new connection for every request, so one host's verified TLS
  connection is never reused for another.

  The request is made by a `Phantom.Webhook.Client`. The default,
  `Phantom.Webhook.Client.Mint`, requires the optional `:mint` dependency:
  `{:mint, "~> 1.10"}`. Set your own with:

      config :phantom_mcp, :webhook_client, MyApp.WebhookClient

  Callers own the headers and the body. See `Phantom.A2A.Push` for one caller.
  """

  import Bitwise

  @timeout :timer.seconds(10)

  @type result ::
          {:ok, %{status: 200..299, body: binary() | nil}}
          | {:error, {:status, pos_integer()} | :timeout | :body_too_large | String.t() | term()}

  @type category :: :connection_refused | :timeout | :tls_error | :http_4xx | :http_5xx

  @doc """
  Check a webhook URL. Returns `:ok`, or `{:error, reason}` with a reason
  that is safe to show the client.

  ## Options

    * `:allow_private_networks` - allow `http` and private addresses, such
      as in development
  """
  @spec validate_url(String.t(), Keyword.t()) :: :ok | {:error, String.t()}
  def validate_url(url, opts \\ []) do
    with {:ok, _uri, _addresses} <- resolve(url, opts), do: :ok
  end

  @doc """
  POST `body` to `url` and wait for the answer.

  Returns `{:ok, %{status: status, body: body}}` for a 2xx answer, and
  `{:error, {:status, status}}` for any other, including a redirect, without
  reading its body. A URL that fails `validate_url/2` returns its reason
  without connecting. Other errors are network errors, such as
  `:econnrefused` or `:timeout`; `error_category/1` names them.

  Each post opens its own connection and closes it after the answer.

  Posts with the `Phantom.Webhook.Client` set in
  `config :phantom_mcp, :webhook_client`, which defaults to
  `Phantom.Webhook.Client.Mint`.

  ## Options

    * `:headers` - a list of `{name, value}` string pairs
    * `:content_type` - defaults to `"application/json"`
    * `:timeout` - milliseconds to connect, and again to answer. Defaults
      to 10 seconds.
    * `:max_body_bytes` - read up to this many bytes of a 2xx answer's
      body, or return `{:error, :body_too_large}`. Defaults to `0`, which
      doesn't read it: the answer's `body` is `nil`.
    * `:allow_private_networks` - as in `validate_url/2`
  """
  @spec post(String.t(), iodata(), Keyword.t()) :: result()
  def post(url, body, opts \\ []) do
    content_type = Keyword.get(opts, :content_type, "application/json")
    headers = [{"content-type", content_type} | Keyword.get(opts, :headers, [])]

    client_opts = [
      timeout: Keyword.get(opts, :timeout, @timeout),
      max_body_bytes: Keyword.get(opts, :max_body_bytes, 0)
    ]

    with {:ok, uri, [address | _]} <- resolve(url, opts) do
      client().post(uri, address, headers, body, client_opts)
    end
  end

  defp client,
    do: Application.get_env(:phantom_mcp, :webhook_client, Phantom.Webhook.Client.Mint)

  @doc """
  Name the failure of a `post/3`, with the `lastError` categories of the MCP
  Events extension. Returns `nil` for a success.

  A redirect counts as `:http_4xx`, since it isn't followed, and a URL that
  failed its check counts as `:connection_refused`, since Phantom refused to
  connect. A connection that broke for another reason, such as the host not
  resolving or closing the connection, also counts as `:connection_refused`.
  """
  @spec error_category(result()) :: category() | nil
  def error_category({:ok, _answer}), do: nil
  def error_category({:error, {:status, status}}) when status >= 500, do: :http_5xx
  def error_category({:error, {:status, _status}}), do: :http_4xx
  def error_category({:error, reason}) when reason in [:timeout, :etimedout], do: :timeout

  def error_category({:error, {:tls_alert, _alert}}), do: :tls_error
  def error_category({:error, {:options, _option}}), do: :tls_error
  def error_category({:error, _reason}), do: :connection_refused

  defp resolve(url, opts) do
    allow_private? = Keyword.get(opts, :allow_private_networks, false)

    with {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(host) and host != "" <-
           URI.new(url),
         :ok <- check_scheme(scheme, allow_private?),
         {:ok, addresses} <- addresses(host),
         :ok <- check_addresses(addresses, allow_private?) do
      {:ok, uri, addresses}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "is not a valid URL"}
    end
  end

  defp check_scheme("https", _allow_private?), do: :ok
  defp check_scheme("http", true), do: :ok
  defp check_scheme(_scheme, _allow_private?), do: {:error, "must use https"}

  defp addresses(host) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]") |> to_charlist()

    case :inet.parse_address(host) do
      {:ok, address} ->
        {:ok, [address]}

      {:error, _} ->
        case Enum.flat_map([:inet, :inet6], &lookup(host, &1)) do
          [] -> {:error, "has a host that doesn't resolve"}
          addresses -> {:ok, addresses}
        end
    end
  end

  defp lookup(host, family) do
    case :inet.getaddrs(host, family) do
      {:ok, addresses} -> addresses
      {:error, _reason} -> []
    end
  end

  defp check_addresses(_addresses, true), do: :ok

  defp check_addresses(addresses, false) do
    if Enum.any?(addresses, &private?/1),
      do: {:error, "resolves to a private address"},
      else: :ok
  end

  # Loopback, private, link-local, shared (CGNAT), benchmarking, multicast,
  # and reserved ranges, which no webhook should need.
  defp private?({a, b, c, _d}) do
    a in [0, 10, 127] or a >= 224 or
      (a == 100 and b in 64..127) or
      (a == 169 and b == 254) or
      (a == 172 and b in 16..31) or
      (a == 192 and b == 168) or
      (a == 192 and b == 0 and c in [0, 2]) or
      (a == 192 and b == 88 and c == 99) or
      (a == 198 and b in 18..19) or
      (a == 198 and b == 51 and c == 100) or
      (a == 203 and b == 0 and c == 113)
  end

  # Unspecified, loopback, and the deprecated IPv4-compatible range.
  defp private?({0, 0, 0, 0, 0, 0, _, _}), do: true
  defp private?({0, 0, 0, 0, 0, 0xFFFF, x, y}), do: private?(v4(x, y))
  defp private?({0, 0, 0, 0, 0xFFFF, 0, x, y}), do: private?(v4(x, y))
  defp private?({0x64, 0xFF9B, 0, 0, 0, 0, x, y}), do: private?(v4(x, y))
  # Local-use NAT64 and discard-only addresses.
  defp private?({0x64, 0xFF9B, 1, _, _, _, _, _}), do: true
  defp private?({0x100, 0, 0, 0, _, _, _, _}), do: true
  # 6to4 embeds an IPv4 address; Teredo and documentation addresses have no use here.
  defp private?({0x2002, x, y, _, _, _, _, _}), do: private?(v4(x, y))
  defp private?({0x2001, second, _, _, _, _, _, _}) when second in [0, 0xDB8], do: true
  # Unique local, link-local, site-local, and multicast.
  defp private?({first, _, _, _, _, _, _, _}) do
    (first &&& 0xFE00) == 0xFC00 or (first &&& 0xFFC0) == 0xFE80 or
      (first &&& 0xFFC0) == 0xFEC0 or (first &&& 0xFF00) == 0xFF00
  end

  defp v4(x, y), do: {x >>> 8, x &&& 0xFF, y >>> 8, y &&& 0xFF}
end
