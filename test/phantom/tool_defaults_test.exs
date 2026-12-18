defmodule Phantom.ToolDefaultsTest do
  use ExUnit.Case, async: true

  alias Phantom.Tool.JSONSchema

  defmodule Tools do
    def __phantom_tool__(:greet) do
      [
        description: "Greet someone",
        input_schema:
          JSONSchema.build_from_fields([JSONSchema.build_field(:name, :string, required: true)]),
        output_schema: %{type: "object", required: [:greeting]},
        read_only: true
      ]
    end

    def __phantom_tool__(_function), do: []

    def greet(%{"name" => name}, session),
      do: {:reply, Phantom.Tool.structured(%{greeting: "Hello, #{name}"}), session}

    def plain(_args, session), do: {:reply, Phantom.Tool.text("plain"), session}
  end

  defmodule Router do
    use Phantom.Router, name: "Defaults", vsn: "1.0"

    tool :greet, Tools
    tool :plain, Tools
  end

  defmodule OverrideRouter do
    use Phantom.Router, name: "Overrides", vsn: "1.0"

    tool :greet, Tools, description: "Mine", read_only: false do
      field :nickname, :string
    end
  end

  import Phantom.Test

  defp tool(router, name),
    do: Enum.find(router.__phantom__(:info).tools, &(&1.name == name))

  test "a bare tool takes its handler's description, schemas and annotations" do
    tool = tool(Router, "greet")

    assert tool.description == "Greet someone"
    assert %JSONSchema{required: ["name"]} = tool.input_schema
    assert %JSONSchema{required: [:greeting]} = tool.output_schema
    assert tool.annotations.read_only_hint == true
  end

  test "a handler with no defaults for the function leaves the tool as declared" do
    tool = tool(Router, "plain")

    assert tool.description == nil
    assert tool.input_schema == nil
  end

  test "what the router declares wins over the handler's defaults" do
    tool = tool(OverrideRouter, "greet")

    assert tool.description == "Mine"
    assert %JSONSchema{fields: [%{name: :nickname}]} = tool.input_schema
    assert tool.annotations.read_only_hint == false
    assert %JSONSchema{required: [:greeting]} = tool.output_schema
  end

  test "the default input schema validates calls" do
    Phantom.Test.start(router: Router)
    session = build_session(Router)

    assert {:jsonrpc_error, %{code: -32602}} = call_tool(session, :greet, %{})

    assert %{structuredContent: %{greeting: "Hello, Ada"}} =
             call_tool(session, :greet, %{name: "Ada"})
  end

  test "a tool added at runtime takes its handler's defaults" do
    tool = Phantom.Tool.build(name: "greet", handler: Tools, function: :greet)

    assert tool.description == "Greet someone"
    assert %JSONSchema{required: ["name"]} = tool.input_schema
  end
end
