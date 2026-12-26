defmodule Phantom.Tools.RuntimeReadingTest do
  # Reading the runtime from code, without an MCP session. Not async: only one
  # call at a time may listen for telemetry, metrics or errors on a node.
  use ExUnit.Case, async: false

  alias Phantom.Tools.Runtime

  doctest Runtime, except: [mask_topic: 1]

  defp local, do: to_string(node())

  describe "every reading function" do
    for {name, args} <- [
          memory: %{},
          system: %{},
          os: %{"window_ms" => 100},
          processes: %{},
          ets: %{},
          ports: %{},
          port: %{"port" => "#Port<0.0>"},
          supervisors: %{},
          db_pool: %{},
          db_stats: %{"show" => "integrity_check"},
          db_repos: %{},
          errors: %{"window_ms" => 1},
          phoenix: %{"show" => "endpoints"},
          telemetry: %{"window_ms" => 1},
          metrics: %{"window_ms" => 1},
          oban: %{"show" => "queues"}
        ] do
      test "#{name} returns capped rows" do
        args = unquote(Macro.escape(args))

        assert {:ok,
                %{rows: rows, total: total, truncated: truncated, notes: notes, errors: errors}} =
                 apply(Runtime, unquote(name), [args, [max_rows: 2]])

        assert length(rows) <= 2
        assert total >= length(rows)
        assert is_boolean(truncated)
        assert Enum.all?(notes, &is_binary/1)
        assert is_list(errors)
      end
    end
  end

  describe "caps" do
    test "a limit can't pass max_rows, and total counts what was cut" do
      assert {:ok, %{rows: [_, _], total: total, truncated: true}} =
               Runtime.processes(%{"limit" => 50}, max_rows: 2)

      assert total > 2
    end

    test "rows are cut to max_bytes" do
      assert {:ok, %{rows: rows, truncated: true}} = Runtime.ets(%{}, max_bytes: 1_000)
      assert byte_size(JSON.encode!(rows)) <= 1_000
    end

    test "a window is cut to max_window_ms" do
      assert {:ok, %{notes: ["window_ms was cut to 5."]}} =
               Runtime.memory(%{"window_ms" => 60_000}, max_window_ms: 5)
    end
  end

  test "a node that passes the deadline is an error, not a failed read" do
    local = local()

    assert {:ok, %{rows: [], errors: [%{node: ^local, error: "timeout"}]}} =
             Runtime.memory(%{}, timeout: 0)
  end

  test "a node that isn't connected is an error, not a failed read" do
    assert {:ok, %{rows: [], errors: [%{node: "nope@nowhere", error: "not connected"}]}} =
             Runtime.memory(%{"nodes" => ["nope@nowhere"]})
  end

  test "system shows the version of the app named in :app" do
    version = to_string(Application.spec(:phantom_mcp, :vsn))

    assert {:ok, %{rows: [%{app: "phantom_mcp", app_version: ^version}]}} =
             Runtime.system(%{}, app: :phantom_mcp)

    assert {:ok, %{rows: [%{app: nil, app_version: nil}]}} = Runtime.system()
  end

  describe "what can't be read is an error" do
    test "process" do
      assert {:error, "No process is registered as nope_not_here."} =
               Runtime.process(%{"process" => "nope_not_here"})
    end

    test "trace" do
      assert {:error, "Mode calls needs a module."} = Runtime.trace(%{"mode" => "calls"})
    end

    test "call_latency" do
      pid = start_supervised!({Task, fn -> Process.sleep(:infinity) end})

      assert {:error, message} = Runtime.call_latency(%{"process" => inspect(pid)})
      assert message =~ "isn't a GenServer"
    end
  end
end
