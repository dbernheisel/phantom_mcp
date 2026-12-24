defmodule Phantom.A2A.TelemetryTest.Agent do
  use Phantom.A2A.Agent, name: "Telemetry", description: "Emits events"

  alias Phantom.A2A.{Message, Part}

  def handle_message(%Message{parts: [%Part{text: "explode"}]}, _ctx), do: raise("boom")
  def handle_message(_message, ctx), do: {:reply, Message.agent("ok"), ctx}
end

defmodule Phantom.A2A.TelemetryTest.Router do
  use Phantom.Router, name: "Telemetry", vsn: "1.0"

  agent "telemetry", Phantom.A2A.TelemetryTest.Agent
end

defmodule Phantom.A2A.TelemetryTest do
  use ExUnit.Case, async: true

  alias Phantom.A2A.TelemetryTest.Router

  setup do
    id = {__MODULE__, make_ref()}

    :telemetry.attach_many(
      id,
      [
        [:phantom, :a2a, :dispatch, :start],
        [:phantom, :a2a, :dispatch, :stop],
        [:phantom, :a2a, :dispatch, :exception],
        [:phantom, :a2a, :push, :start],
        [:phantom, :a2a, :push, :stop],
        [:phantom, :a2a, :push, :exception]
      ],
      &__MODULE__.handle_event/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  def handle_event(event, measurements, meta, test) do
    if meta[:router] == Router or meta[:url] == "http://127.0.0.1:1/hook",
      do: send(test, {:telemetry, event, measurements, meta})
  end

  defp send_message(text, headers \\ []) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "SendMessage",
      "params" => %{
        "message" => %{"messageId" => "m1", "role" => "ROLE_USER", "parts" => [%{"text" => text}]}
      }
    }

    :post
    |> Plug.Test.conn("/telemetry", JSON.encode!(body))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("a2a-version", "1.0")
    |> then(
      &Enum.reduce(headers, &1, fn {k, v}, conn -> Plug.Conn.put_req_header(conn, k, v) end)
    )
    |> Phantom.A2A.Plug.call(Phantom.A2A.Plug.init(router: Router))
  end

  test "each request is a dispatch span, with the client's trace context" do
    send_message("hi", [{"traceparent", "00-abc-def-01"}, {"tracestate", "vendor=1"}])

    assert_received {:telemetry, [:phantom, :a2a, :dispatch, :start], %{system_time: _}, meta}

    assert %{
             router: Router,
             agent_id: "telemetry",
             method: "SendMessage",
             params: %{"message" => _},
             session: %Phantom.Session{},
             trace_context: %{traceparent: "00-abc-def-01", tracestate: "vendor=1"}
           } = meta

    assert_received {:telemetry, [:phantom, :a2a, :dispatch, :stop], %{duration: _},
                     %{method: "SendMessage", result: {:ok, %{"message" => _}}}}
  end

  test "a raise is an exception event" do
    assert_raise RuntimeError, "boom", fn -> send_message("explode") end

    assert_received {:telemetry, [:phantom, :a2a, :dispatch, :exception], %{duration: _},
                     %{
                       kind: :error,
                       reason: %RuntimeError{message: "boom"},
                       agent_id: "telemetry"
                     }}
  end

  test "each push delivery is a span" do
    config = %Phantom.A2A.PushConfig{id: "c1", task_id: "t1", url: "http://127.0.0.1:1/hook"}
    event = %{Phantom.A2A.Task.status(:completed) | task_id: "t1", context_id: "c"}

    assert {:error, _reason} =
             Phantom.A2A.Push.deliver(config, event, allow_private_networks: true)

    assert_received {:telemetry, [:phantom, :a2a, :push, :start], _,
                     %{task_id: "t1", config_id: "c1"}}

    assert_received {:telemetry, [:phantom, :a2a, :push, :stop], _,
                     %{result: {:error, _}, attempt: nil, retries_left: nil}}
  end

  describe "a push says which attempt it is, and how many are left" do
    @config %Phantom.A2A.PushConfig{id: "c1", task_id: "t1", url: "http://127.0.0.1:1/hook"}

    test "when it can be tried again" do
      assert {:error, _reason} =
               Phantom.A2A.Push.deliver(@config, Phantom.A2A.Task.status(:completed),
                 allow_private_networks: true,
                 attempt: 2,
                 retries_left: 3
               )

      for event <- [:start, :stop] do
        assert_received {:telemetry, [:phantom, :a2a, :push, ^event], _,
                         %{attempt: 2, retries_left: 3}}
      end
    end

    test "when the application decides what to retry, also after a failure Phantom doesn't" do
      assert {:error, "must use https"} =
               Phantom.A2A.Push.deliver(@config, Phantom.A2A.Task.status(:completed),
                 attempt: 1,
                 retries_left: 3
               )

      assert_received {:telemetry, [:phantom, :a2a, :push, :stop], _, %{retries_left: 3}}
    end

    test "when it raises" do
      assert_raise FunctionClauseError, fn ->
        Phantom.A2A.Push.deliver(@config, :not_an_event, attempt: 1, retries_left: 3)
      end

      assert_received {:telemetry, [:phantom, :a2a, :push, :exception], _,
                       %{attempt: 1, retries_left: 3}}
    end
  end
end
