defmodule Phantom.PubSubDeprecationTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Session

  # Each test names its own PubSub, since each option and value warns once,
  # and matches only the warning that names it: other async tests' logs may
  # be captured too.
  defp warning(where, pubsub), do: "`pubsub: #{inspect(pubsub)}` on #{where} is deprecated"

  setup ctx do
    Phantom.Test.Warnings.forget_on_exit(ctx.test)
  end

  describe "Phantom.Plug" do
    test "warns that pubsub: is deprecated", ctx do
      log =
        capture_log(fn ->
          opts = Phantom.Plug.init(router: Test.MCP.Router, pubsub: ctx.test)
          assert opts.router == Test.MCP.Router
        end)

      assert log =~ warning("Phantom.Plug", ctx.test)
      assert log =~ "Phantom 0.11 removes the option"
    end

    test "warns once, though Phoenix may call init/1 on every request", ctx do
      log =
        capture_log(fn ->
          Phantom.Plug.init(router: Test.MCP.Router, pubsub: ctx.test)
          Phantom.Plug.init(router: Test.MCP.Router, pubsub: ctx.test)
        end)

      assert [_before, _after] = String.split(log, warning("Phantom.Plug", ctx.test))
    end

    test "doesn't warn without pubsub:" do
      refute capture_log(fn -> Phantom.Plug.init(router: Test.MCP.Router) end) =~
               "` on Phantom.Plug is deprecated"
    end
  end

  test "Phantom.A2A.Plug doesn't warn about pubsub:, which it still uses", ctx do
    log = capture_log(fn -> Phantom.A2A.Plug.init(router: Test.MCP.Router, pubsub: ctx.test) end)
    refute log =~ inspect(ctx.test)
  end

  describe "Phantom.Test" do
    test "start/1 warns that pubsub: is deprecated", ctx do
      log =
        capture_log(fn ->
          assert :ok = Phantom.Test.start(router: Test.MCP.Router, pubsub: ctx.test)
        end)

      assert log =~ warning("Phantom.Test.start/1", ctx.test)
      assert log =~ "Phantom 0.11 removes the option"
    end

    test "build_session/2 warns that pubsub: is deprecated", ctx do
      log =
        capture_log(fn ->
          assert %Session{} = Phantom.Test.build_session(Test.MCP.Router, pubsub: ctx.test)
        end)

      assert log =~ warning("Phantom.Test.build_session/2", ctx.test)
      assert log =~ "Phantom 0.11 removes the option"
    end

    test "doesn't warn without pubsub:" do
      log =
        capture_log(fn ->
          Phantom.Test.start(router: Test.MCP.Router)
          Phantom.Test.build_session(Test.MCP.Router)
        end)

      refute log =~ "` on Phantom.Test.start/1 is deprecated"
      refute log =~ "` on Phantom.Test.build_session/2 is deprecated"
    end
  end
end
