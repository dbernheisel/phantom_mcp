defmodule Phantom.Webhook.ClientTest do
  # Sets `config :phantom_mcp, :webhook_client`, which every post reads.
  use ExUnit.Case, async: false

  alias Phantom.Webhook

  defmodule Recorder do
    @behaviour Phantom.Webhook.Client

    @impl true
    def post(uri, address, headers, body, opts) do
      send(Phantom.Webhook.ClientTest, {:post, uri, address, headers, body, opts})
      {:ok, %{status: 202, body: nil}}
    end
  end

  setup do
    Process.register(self(), __MODULE__)
    Application.put_env(:phantom_mcp, :webhook_client, Recorder)
    on_exit(fn -> Application.delete_env(:phantom_mcp, :webhook_client) end)
  end

  test "posts with the configured client, at the address that was checked" do
    assert {:ok, %{status: 202, body: nil}} =
             Webhook.post("http://127.0.0.1:4000/hook?event=1", "{}",
               allow_private_networks: true,
               headers: [{"authorization", "Bearer secret"}],
               timeout: 250,
               max_body_bytes: 8
             )

    assert_received {:post, uri, {127, 0, 0, 1}, headers, "{}", opts}

    assert %URI{scheme: "http", host: "127.0.0.1", port: 4000, path: "/hook", query: "event=1"} =
             uri

    assert headers == [{"content-type", "application/json"}, {"authorization", "Bearer secret"}]
    assert Enum.sort(opts) == [max_body_bytes: 8, timeout: 250]
  end

  test "gives the client the defaults for :timeout and :max_body_bytes" do
    assert {:ok, _answer} =
             Webhook.post("http://127.0.0.1:4000/hook", "{}", allow_private_networks: true)

    assert_received {:post, _uri, _address, _headers, _body, opts}
    assert Enum.sort(opts) == [max_body_bytes: 0, timeout: 10_000]
  end

  test "a URL that fails its check never reaches the client" do
    assert {:error, "resolves to a private address"} =
             Webhook.post("https://127.0.0.1/hook", "{}")

    assert {:error, "must use https"} = Webhook.post("http://example.com/hook", "{}")
    refute_received {:post, _uri, _address, _headers, _body, _opts}
  end
end
