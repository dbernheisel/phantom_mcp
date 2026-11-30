defmodule Phantom.WebhookTest do
  use ExUnit.Case, async: true

  alias Phantom.Webhook

  defp start_receiver(plug) do
    {:ok, pid} =
      start_supervised({Bandit, plug: plug, ip: :loopback, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/hook"
  end

  # Streams chunks until the client hangs up.
  defp endless_body(conn, _opts, status) do
    conn = Plug.Conn.send_chunked(conn, status)
    chunk = :binary.copy("x", 64 * 1024)

    Stream.repeatedly(fn -> Plug.Conn.chunk(conn, chunk) end)
    |> Enum.find(&match?({:error, _}, &1))

    conn
  end

  defp closed_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: :loopback)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  describe "validate_url/2" do
    test "allows public https URLs" do
      assert :ok = Webhook.validate_url("https://93.184.216.34/hook")
      assert :ok = Webhook.validate_url("https://[2606:4700:4700::1111]/hook")
    end

    test "refuses other schemes, plain http, private addresses, and non-URLs" do
      for url <- [
            "ftp://93.184.216.34/hook",
            "http://93.184.216.34/hook",
            "https://127.0.0.1/hook",
            "https://10.1.2.3/hook",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/hook",
            "https://[fd00::1]/hook",
            "https://localhost/hook",
            "not a url"
          ] do
        assert {:error, reason} = Webhook.validate_url(url), url
        assert is_binary(reason)
      end
    end

    test "allow_private_networks allows private addresses and plain http" do
      assert :ok =
               Webhook.validate_url("http://127.0.0.1:4000/hook", allow_private_networks: true)
    end
  end

  describe "post/3" do
    test "sends the body, content type, headers, and the URL's host" do
      test = self()

      url =
        start_receiver(fn conn, _opts ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:received, conn.method, conn.request_path, conn.req_headers, body})
          Plug.Conn.send_resp(conn, 204, "")
        end)

      assert {:ok, %{status: 204, body: nil}} =
               Webhook.post(url, ~s({"a":1}),
                 content_type: "application/json",
                 headers: [{"x-custom", "yes"}],
                 allow_private_networks: true
               )

      assert_receive {:received, "POST", "/hook", headers, ~s({"a":1})}
      assert {"content-type", "application/json"} in headers
      assert {"x-custom", "yes"} in headers
      %URI{port: port} = URI.parse(url)
      assert {"host", "127.0.0.1:#{port}"} in headers
    end

    test "refuses a private URL without connecting" do
      assert {:error, "resolves to a private address"} =
               Webhook.post("https://127.0.0.1/hook", "{}")
    end

    test "returns the status of an answer that isn't 2xx, and doesn't follow redirects" do
      url =
        start_receiver(fn conn, _opts ->
          case conn.query_string do
            "status=302" ->
              conn
              |> Plug.Conn.put_resp_header("location", "http://127.0.0.1:1/elsewhere")
              |> Plug.Conn.send_resp(302, "")

            "status=" <> status ->
              Plug.Conn.send_resp(conn, String.to_integer(status), "")
          end
        end)

      for status <- [302, 404, 410, 503] do
        assert {:error, {:status, ^status}} =
                 Webhook.post(url <> "?status=#{status}", "{}", allow_private_networks: true)
      end
    end

    test "reads up to :max_body_bytes of a 2xx answer's body" do
      url =
        start_receiver(fn conn, _opts ->
          Plug.Conn.send_resp(conn, 200, ~s({"challenge":"n"}))
        end)

      assert {:ok, %{status: 200, body: ~s({"challenge":"n"})}} =
               Webhook.post(url, "{}", allow_private_networks: true, max_body_bytes: 1_024)

      assert {:error, :body_too_large} =
               Webhook.post(url, "{}", allow_private_networks: true, max_body_bytes: 4)
    end

    test "doesn't read the body of an answer that isn't 2xx" do
      url = start_receiver(&endless_body(&1, &2, 500))

      {time, result} =
        :timer.tc(fn ->
          Webhook.post(url, "{}", allow_private_networks: true, timeout: 5_000)
        end)

      assert result == {:error, {:status, 500}}
      assert time < 2_000_000
    end

    test "stops reading a 2xx body past :max_body_bytes" do
      url = start_receiver(&endless_body(&1, &2, 202))

      {time, result} =
        :timer.tc(fn ->
          Webhook.post(url, "{}",
            allow_private_networks: true,
            max_body_bytes: 1_024,
            timeout: 5_000
          )
        end)

      assert result == {:error, :body_too_large}
      assert time < 2_000_000
    end

    test "opens a new connection for each post" do
      test = self()

      url =
        start_receiver(fn conn, _opts ->
          %{port: port} = Plug.Conn.get_peer_data(conn)
          send(test, {:peer_port, port})
          Plug.Conn.send_resp(conn, 202, "")
        end)

      for _ <- 1..2 do
        assert {:ok, %{status: 202}} = Webhook.post(url, "{}", allow_private_networks: true)
      end

      assert_receive {:peer_port, first}
      assert_receive {:peer_port, second}
      assert first != second
    end

    test "gives up after :timeout" do
      url =
        start_receiver(fn conn, _opts ->
          Process.sleep(1_000)
          Plug.Conn.send_resp(conn, 200, "")
        end)

      assert {:error, reason} =
               Webhook.post(url, "{}", allow_private_networks: true, timeout: 100)

      assert Webhook.error_category({:error, reason}) == :timeout
    end
  end

  describe "error_category/1" do
    test "names the Events lastError category of a failed post" do
      assert Webhook.error_category({:error, {:status, 404}}) == :http_4xx
      assert Webhook.error_category({:error, {:status, 302}}) == :http_4xx
      assert Webhook.error_category({:error, {:status, 503}}) == :http_5xx
      assert Webhook.error_category({:error, :timeout}) == :timeout

      assert Webhook.error_category({:error, "resolves to a private address"}) ==
               :connection_refused

      assert Webhook.error_category({:ok, %{status: 200, body: nil}}) == nil
    end

    test "a closed port is connection_refused" do
      result =
        Webhook.post("http://127.0.0.1:#{closed_port()}/hook", "{}", allow_private_networks: true)

      assert Webhook.error_category(result) == :connection_refused
    end

    test "a server whose certificate isn't trusted is tls_error" do
      chain = %{root: [], intermediates: [], peer: []}

      %{server_config: server} =
        :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

      {:ok, pid} =
        start_supervised(
          {Bandit,
           plug: fn conn, _opts -> Plug.Conn.send_resp(conn, 200, "") end,
           scheme: :https,
           ip: :loopback,
           port: 0,
           startup_log: false,
           thousand_island_options: [transport_options: Keyword.take(server, [:cert, :key])]}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

      ExUnit.CaptureLog.capture_log(fn ->
        result =
          Webhook.post("https://127.0.0.1:#{port}/hook", "{}",
            allow_private_networks: true,
            timeout: 2_000
          )

        send(self(), {:result, result})
      end)

      assert_received {:result, result}
      assert Webhook.error_category(result) == :tls_error
    end
  end
end
