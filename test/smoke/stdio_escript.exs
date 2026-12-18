# Runs Phantom.Stdio as an escript built with `app: nil` does, as the
# Phantom.Stdio docs show: no application started but the ones `main/1`
# starts itself.
#
#     elixir test/smoke/stdio_escript.exs

Mix.install([{:phantom_mcp, path: Path.expand("../..", __DIR__)}],
  force: true,
  start_applications: false
)

Application.ensure_all_started(:ex_unit)
ExUnit.start()

defmodule Smoke.StdioRouter do
  use Phantom.Router, name: "Smoke", vsn: "1.0"

  tool :echo, description: "Echo"
  def echo(_args, session), do: {:reply, Phantom.Tool.text("ok"), session}
end

defmodule Smoke.StdioEscriptTest do
  use ExUnit.Case

  test "a stdio server changes its tool list at runtime" do
    Application.ensure_all_started(:telemetry)
    {:ok, input} = StringIO.open("")
    {:ok, output} = StringIO.open("")

    start_supervised!(
      {Phantom.Stdio, router: Smoke.StdioRouter, input: input, output: output, log: false}
    )

    assert :ok =
             Phantom.Cache.add_tool(Smoke.StdioRouter, %{
               name: "added",
               handler: Smoke.StdioRouter,
               function: :echo
             })
  end
end
