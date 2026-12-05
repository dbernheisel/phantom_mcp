defmodule Phantom.Webhook.Client.Mint do
  @moduledoc """
  The default `Phantom.Webhook.Client`, built on [Mint](https://hexdocs.pm/mint).

  Requires the optional `:mint` dependency: `{:mint, "~> 1.10"}`.

  Each post opens its own connection to the address that was checked, speaks
  HTTP/1.1, and closes the connection after the answer.
  """

  @behaviour Phantom.Webhook.Client

  @compile {:no_warn_undefined, Mint.HTTP}

  @impl true
  def post(%URI{} = uri, address, headers, body, opts) do
    if not Code.ensure_loaded?(Mint.HTTP) do
      raise """
      Phantom.Webhook.Client.Mint requires the :mint dependency:

          {:mint, "~> 1.10"}

      Or set your own Phantom.Webhook.Client:

          config :phantom_mcp, :webhook_client, MyApp.WebhookClient
      """
    end

    timeout = Keyword.fetch!(opts, :timeout)
    max_body_bytes = Keyword.fetch!(opts, :max_body_bytes)

    with {:ok, conn} <- connect(uri, address, timeout) do
      {result, conn} =
        case Mint.HTTP.request(conn, "POST", request_target(uri), headers(uri, headers), body) do
          {:ok, conn, ref} ->
            deadline = System.monotonic_time(:millisecond) + timeout
            await_answer(conn, ref, deadline, max_body_bytes, %{status: nil, body: [], size: 0})

          {:error, conn, error} ->
            {{:error, reason(error)}, conn}
        end

      Mint.HTTP.close(conn)
      result
    end
  end

  # Connect to the address that was checked. Mint sends the URL's host as SNI
  # and checks the certificate against it.
  defp connect(uri, address, timeout) do
    transport_opts =
      [timeout: timeout, inet6: tuple_size(address) == 8] ++ tls(uri)

    case Mint.HTTP.connect(scheme(uri), address, uri.port,
           hostname: uri.host,
           mode: :passive,
           protocols: [:http1],
           transport_opts: transport_opts
         ) do
      {:ok, conn} -> {:ok, conn}
      {:error, error} -> {:error, reason(error)}
    end
  end

  defp scheme(%URI{scheme: "https"}), do: :https
  defp scheme(%URI{scheme: "http"}), do: :http

  defp tls(%URI{scheme: "https", host: host}) do
    sni =
      case :inet.parse_address(to_charlist(host)) do
        {:ok, _ip} -> [server_name_indication: :disable]
        {:error, _} -> [server_name_indication: to_charlist(host)]
      end

    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ] ++ sni
  end

  defp tls(_uri), do: []

  defp request_target(%URI{path: path, query: query}) do
    path = if path in [nil, ""], do: "/", else: path
    if query, do: path <> "?" <> query, else: path
  end

  # Reads only the status of an answer that isn't 2xx, and at most
  # `max_body_bytes` of a 2xx answer's body.
  defp await_answer(conn, ref, deadline, max_body_bytes, answer) do
    case Mint.HTTP.recv(conn, 0, remaining(deadline)) do
      {:ok, conn, responses} ->
        case Enum.reduce_while(responses, {:cont, answer}, &answer(&1, &2, ref, max_body_bytes)) do
          {:cont, answer} -> await_answer(conn, ref, deadline, max_body_bytes, answer)
          {:halt, result} -> {result, conn}
        end

      {:error, conn, error, _responses} ->
        {{:error, reason(error)}, conn}
    end
  end

  defp answer({:status, ref, status}, {:cont, answer}, ref, max_body_bytes) do
    cond do
      status in 100..199 -> {:cont, {:cont, answer}}
      status not in 200..299 -> {:halt, {:halt, {:error, {:status, status}}}}
      max_body_bytes == 0 -> {:halt, {:halt, {:ok, %{status: status, body: nil}}}}
      true -> {:cont, {:cont, %{answer | status: status}}}
    end
  end

  defp answer({:data, ref, data}, {:cont, answer}, ref, max_body_bytes) do
    size = answer.size + byte_size(data)

    if size > max_body_bytes,
      do: {:halt, {:halt, {:error, :body_too_large}}},
      else: {:cont, {:cont, %{answer | body: [answer.body | data], size: size}}}
  end

  defp answer({:done, ref}, {:cont, answer}, ref, _max_body_bytes),
    do: {:halt, {:halt, {:ok, %{status: answer.status, body: IO.iodata_to_binary(answer.body)}}}}

  defp answer({:error, ref, error}, _acc, ref, _max_body_bytes),
    do: {:halt, {:halt, {:error, reason(error)}}}

  defp answer(_headers, acc, _ref, _max_body_bytes), do: {:cont, acc}

  defp reason(%{__struct__: struct, reason: reason})
       when struct in [Mint.TransportError, Mint.HTTPError],
       do: reason

  defp reason(error), do: error

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Mint adds no brackets to an IPv6 host, so Phantom sends the Host header.
  defp headers(uri, headers) do
    name = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host
    host = if uri.port == URI.default_port(uri.scheme), do: name, else: "#{name}:#{uri.port}"

    [{"host", host} | headers]
  end
end
