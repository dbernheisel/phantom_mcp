defmodule Phantom.ToolHandlerModuleTest do
  use ExUnit.Case, async: true

  defmodule Tools do
    def greet(_args, session), do: {:reply, Phantom.Tool.text("Hello"), session}
  end

  defmodule Router do
    use Phantom.Router, name: "HandlerModule", vsn: "1.0"

    tool :greet, Tools
  end

  import Phantom.Test

  test "a tool with only a handler module calls the function named after it" do
    assert [%{name: "greet", handler: Tools, function: :greet}] = Router.__phantom__(:info).tools

    Phantom.Test.start(router: Router)

    Router
    |> build_session()
    |> call_tool(:greet)
    |> assert_tool_text("Hello")
  end
end
