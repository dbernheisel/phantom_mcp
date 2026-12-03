defmodule Phantom.EventsDistributedTest do
  use Phantom.Test.NodeCase

  @node1 :"node1@127.0.0.1"
  @node1_port 4101
  @node2_port 4102
  @meta %{
    "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  defp body(id, method, params),
    do: %{jsonrpc: "2.0", id: id, method: method, params: Map.put(params, "_meta", @meta)}

  defp headers(method) do
    [
      {"mcp-protocol-version", "2026-07-28"},
      {"mcp-method", method},
      {"mcp-name", "test.pinged"}
    ]
  end

  defp poll(port, cursor) do
    params = %{"name" => "test.pinged", "arguments" => %{}, "cursor" => cursor}

    %{body: sse} =
      Req.post!("http://127.0.0.1:#{port}/",
        json: body(1, "events/poll", params),
        headers: [{"accept", "application/json, text/event-stream"} | headers("events/poll")]
      )

    [data] = Regex.run(~r/^data: (.*)$/m, sse, capture: :all_but_first)
    JSON.decode!(data)["result"]
  end

  # Test modules aren't loaded on the peers, so no anonymous functions.
  defp emit_on(node, event_id) do
    :rpc.call(node, Phantom.Event, :emit, [
      Test.MCP.Router,
      "test.pinged",
      [event_id: event_id, data: %{}]
    ])
  end

  defp poll_until_event(port, cursor, attempts \\ 50) do
    case poll(port, cursor) do
      %{"events" => [_ | _] = events} ->
        events

      _ when attempts > 0 ->
        Process.sleep(50)
        poll_until_event(port, cursor, attempts - 1)

      result ->
        flunk("no events: #{inspect(result)}")
    end
  end

  test "an event emitted on one node reaches a poll on another" do
    %{"cursor" => cursor, "events" => []} = poll(@node2_port, nil)
    :ok = emit_on(@node1, "from-node1")

    assert [%{"eventId" => "from-node1", "name" => "test.pinged"}] =
             poll_until_event(@node2_port, cursor)
  end

  test "an event emitted on one node reaches a push stream on another" do
    params = %{"name" => "test.pinged", "arguments" => %{}}

    resp =
      post_mcp(@node2_port, body("stream", "events/stream", params),
        headers: headers("events/stream")
      )

    assert poll_for_sse_event(resp, 5_000, &(&1["method"] == "notifications/events/active"))
    :ok = emit_on(@node1, "pushed")

    assert %{"params" => %{"eventId" => "pushed"}} =
             poll_for_sse_event(resp, 5_000, &(&1["method"] == "notifications/events/event"))
  end
end
