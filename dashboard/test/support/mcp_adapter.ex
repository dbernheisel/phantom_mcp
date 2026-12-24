defmodule Phantom.DashboardTest.MCPAdapter do
  # Plug's test adapter, which also sends the test each JSON-RPC message as it's
  # written to the stream, as `{:message, payload}`.
  alias Plug.Adapters.Test.Conn

  defdelegate send_resp(state, status, headers, body), to: Conn
  defdelegate send_chunked(state, status, headers), to: Conn
  defdelegate read_req_body(state, opts), to: Conn
  defdelegate get_peer_data(state), to: Conn
  defdelegate get_http_protocol(state), to: Conn

  def chunk(%{owner: owner} = state, body) do
    body = IO.iodata_to_binary(body)

    for "data: {" <> json <- String.split(body, "\n"),
        do: send(owner, {:message, JSON.decode!("{" <> json)})

    Conn.chunk(state, body)
  end
end
