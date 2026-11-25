defmodule Phantom.Webhook do
  @moduledoc """
  POSTs to a URL a client gave the server, such as an A2A push notification
  config or an Events webhook subscription.

  The URL comes from a client, so Phantom checks it before every request: it
  must use `https`, and every address its host resolves to must be public, so
  a client can't make the server call into its own network. The request
  connects to the address that was checked, sending the URL's host in the
  `Host` header and TLS SNI, so a second DNS lookup can't point it elsewhere.
  It doesn't follow redirects.

  Callers own the headers and the body. See `Phantom.A2A.Push` for one caller.
  """

  import Bitwise

  @timeout :timer.seconds(10)
  @profile :phantom_webhook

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
  `{:error, {:status, status}}` for any other, including a redirect. A URL
  that fails `validate_url/2` returns its reason without connecting. Other
  errors are the network errors of `:httpc`; `error_category/1` names them.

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
    timeout = Keyword.get(opts, :timeout, @timeout)
    max_body_bytes = Keyword.get(opts, :max_body_bytes, 0)
    content_type = Keyword.get(opts, :content_type, "application/json")

    with {:ok, uri, [address | _]} <- resolve(url, opts) do
      request = {
        address_url(uri, address),
        headers(uri, Keyword.get(opts, :headers, [])),
        to_charlist(content_type),
        body
      }

      http_opts = [timeout: timeout, connect_timeout: timeout, autoredirect: false] ++ ssl(uri)

      case :httpc.request(:post, request, http_opts, [sync: false, stream: :self], @profile) do
        {:ok, request_id} ->
          deadline = System.monotonic_time(:millisecond) + 2 * timeout
          await_answer(request_id, deadline, max_body_bytes)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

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

  def error_category({:error, {:failed_connect, details}}) when is_list(details) do
    Enum.find_value(details, :connection_refused, fn
      {_family, _families, reason} when reason in [:timeout, :etimedout] -> :timeout
      {_family, _families, {:tls_alert, _alert}} -> :tls_error
      {_family, _families, {:options, _option}} -> :tls_error
      _detail -> nil
    end)
  end

  def error_category({:error, {:tls_alert, _alert}}), do: :tls_error
  def error_category({:error, _reason}), do: :connection_refused

  @doc false
  # This profile reaches IPv6-only webhooks and keeps the default `:httpc` profile unchanged.
  def start_profile do
    case :inets.start(:httpc, profile: @profile) do
      {:ok, _pid} -> :httpc.set_options([ipfamily: :inet6fb4], @profile)
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  # `:httpc` streams only the body of a 200 answer; other answers arrive whole.
  defp await_answer(request_id, deadline, max_body_bytes) do
    receive do
      {:http, {^request_id, :stream_start, _headers}} when max_body_bytes == 0 ->
        :httpc.cancel_request(request_id, @profile)
        {:ok, %{status: 200, body: nil}}

      {:http, {^request_id, :stream_start, _headers}} ->
        await_body(request_id, deadline, max_body_bytes, [], 0)

      {:http, {^request_id, {{_version, status, _reason}, _headers, body}}}
      when status in 200..299 ->
        answer(status, body, max_body_bytes)

      {:http, {^request_id, {{_version, status, _reason}, _headers, _body}}} ->
        {:error, {:status, status}}

      {:http, {^request_id, {:error, reason}}} ->
        {:error, reason}
    after
      remaining(deadline) ->
        :httpc.cancel_request(request_id, @profile)
        {:error, :timeout}
    end
  end

  defp await_body(request_id, deadline, max_body_bytes, chunks, size) do
    receive do
      {:http, {^request_id, :stream, chunk}} when size + byte_size(chunk) > max_body_bytes ->
        :httpc.cancel_request(request_id, @profile)
        {:error, :body_too_large}

      {:http, {^request_id, :stream, chunk}} ->
        await_body(
          request_id,
          deadline,
          max_body_bytes,
          [chunks | chunk],
          size + byte_size(chunk)
        )

      {:http, {^request_id, :stream_end, _headers}} ->
        {:ok, %{status: 200, body: IO.iodata_to_binary(chunks)}}

      {:http, {^request_id, {:error, reason}}} ->
        {:error, reason}
    after
      remaining(deadline) ->
        :httpc.cancel_request(request_id, @profile)
        {:error, :timeout}
    end
  end

  defp answer(status, _body, 0), do: {:ok, %{status: status, body: nil}}

  defp answer(_status, body, max_body_bytes) when byte_size(body) > max_body_bytes,
    do: {:error, :body_too_large}

  defp answer(status, body, _max_body_bytes), do: {:ok, %{status: status, body: body}}

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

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

  # Connect to the address that was checked. TLS still checks the certificate for the host.
  defp address_url(uri, address) do
    host = address |> :inet.ntoa() |> to_string()

    %{uri | host: host} |> URI.to_string() |> to_charlist()
  end

  defp headers(uri, headers) do
    name = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    host = if uri.port == URI.default_port(uri.scheme), do: name, else: "#{name}:#{uri.port}"

    [{~c"host", to_charlist(host)} | for({k, v} <- headers, do: {to_charlist(k), to_charlist(v)})]
  end

  defp ssl(%URI{scheme: "https", host: host}) do
    host = to_charlist(host)

    sni =
      case :inet.parse_address(host) do
        {:ok, _ip} -> []
        {:error, _} -> [server_name_indication: host]
      end

    [
      ssl:
        [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ] ++ sni
    ]
  end

  defp ssl(_uri), do: []
end
