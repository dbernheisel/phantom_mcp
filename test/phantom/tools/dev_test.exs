defmodule Phantom.Tools.DevTest do
  use ExUnit.Case, async: true

  require Logger

  alias Phantom.Tools.Dev
  alias Phantom.Tools.Dev.LogBuffer

  defmodule Router do
    use Phantom.Router, name: "Dev", vsn: "1.0"

    tool :get_docs, Phantom.Tools.Dev
    tool :get_source_location, Phantom.Tools.Dev
    tool :execute_sql, Phantom.Tools.Dev
  end

  # Stands in for an Ecto repo: Ecto SQL repos define query/3.
  defmodule FakeRepo do
    def query("SELECT boom", _params, _opts), do: {:error, %RuntimeError{message: "syntax error"}}

    def query(sql, params, _opts) do
      {:ok,
       %{
         columns: ["sql", "param", "at"],
         rows: [[sql, List.first(params), ~D[2026-12-18]], ["again", <<0xFF>>, nil]],
         num_rows: 2
       }}
    end
  end

  defmodule Wrapped do
    defdelegate __phantom_tool__(function), to: Phantom.Tools.Dev

    def get_logs(args, session), do: Dev.get_logs(args, session, buffer: session.assigns.buffer)

    def execute_sql(args, session),
      do: Dev.execute_sql(args, session, repo: Phantom.Tools.DevTest.FakeRepo, max_rows: 1)
  end

  defmodule WrappedRouter do
    use Phantom.Router, name: "DevWrapped", vsn: "1.0"

    tool :get_logs, Phantom.Tools.DevTest.Wrapped
    tool :execute_sql, Phantom.Tools.DevTest.Wrapped
  end

  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: WrappedRouter)
    {:ok, session: build_session(Router), wrapped: build_session(WrappedRouter)}
  end

  defp text(%{content: [%{type: :text, text: text} | _]}), do: text
  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  test "declarations list with a description and input schema" do
    for tool <- Router.__phantom__(:info).tools ++ WrappedRouter.__phantom__(:info).tools do
      assert is_binary(tool.description) and tool.description != ""
      assert tool.input_schema
    end
  end

  describe "get_docs" do
    test "documents a module", %{session: session} do
      text = session |> call_tool(:get_docs, %{reference: "Phantom.Cache"}) |> text()
      assert text =~ "# Phantom.Cache"
      assert text =~ "Storage for tooling specifications"
      assert text =~ "register/1"
    end

    test "documents a function by name and arity", %{session: session} do
      text = session |> call_tool(:get_docs, %{reference: "Phantom.Cache.register/1"}) |> text()
      assert text =~ "Phantom.Cache.register(router)"
      assert text =~ "Initialize the cache"
    end

    test "documents an Erlang function", %{session: session} do
      text = session |> call_tool(:get_docs, %{reference: ":lists.reverse/1"}) |> text()
      assert text =~ "reverse"
    end

    test "an unknown module is a tool error", %{session: session} do
      session
      |> call_tool(:get_docs, %{reference: "No.Such.ModuleAnywhere"})
      |> assert_tool_error(~r/No module/)
    end
  end

  describe "get_source_location" do
    test "finds a module", %{session: session} do
      assert %{locations: [%{file: file, line: line}]} =
               session
               |> call_tool(:get_source_location, %{reference: "Phantom.Cache"})
               |> structured()

      assert String.ends_with?(file, "lib/phantom/cache.ex")
      assert line == 1
    end

    test "finds a function", %{session: session} do
      assert %{locations: [%{file: file, line: line, function: "register/1"}]} =
               session
               |> call_tool(:get_source_location, %{reference: "Phantom.Cache.register/1"})
               |> structured()

      assert String.ends_with?(file, "lib/phantom/cache.ex")

      assert file |> File.read!() |> String.split("\n") |> Enum.at(line - 1) =~
               "def register(router)"
    end
  end

  describe "get_logs" do
    @describetag :capture_log

    setup %{test: test} do
      start_supervised!({LogBuffer, name: test, max_lines: 5})
      {:ok, wrapped: build_session(WrappedRouter, assigns: %{buffer: test})}
    end

    test "returns lines logged after it starts, newest last",
         %{wrapped: wrapped, test: test} do
      marker = "marker #{inspect(test)}"
      Logger.error("#{marker} one")
      Logger.warning("#{marker} two")

      assert %{lines: lines} =
               wrapped |> call_tool(:get_logs, %{grep: marker}) |> structured()

      assert [%{level: "error", message: message_one}, %{level: "warning", message: message_two}] =
               lines

      assert message_one =~ "one" and message_two =~ "two"
    end

    test "filters by level", %{wrapped: wrapped, test: test} do
      marker = "marker #{inspect(test)}"
      Logger.error("#{marker} bad")
      Logger.warning("#{marker} meh")

      assert %{lines: [%{level: "error"}]} =
               wrapped |> call_tool(:get_logs, %{grep: marker, level: "error"}) |> structured()
    end

    test "keeps no more than its cap", %{wrapped: wrapped, test: test} do
      marker = "marker #{inspect(test)}"
      for n <- 1..20, do: Logger.error("#{marker} #{n}")

      assert %{lines: lines} = wrapped |> call_tool(:get_logs, %{tail: 100}) |> structured()
      assert length(lines) <= 5
      assert List.last(lines).message =~ "#{marker} 20"
      assert :ets.info(test, :size) <= 5
    end

    test "without a running buffer it says how to start one", %{session: session} do
      Dev.get_logs(%{}, session, buffer: :no_such_buffer)
      |> elem(1)
      |> assert_tool_error(~r/LogBuffer/)
    end
  end

  describe "execute_sql" do
    test "runs through the repo the options name", %{wrapped: wrapped} do
      assert %{columns: ["sql", "param", "at"], rows: [row], num_rows: 2, truncated: true} =
               wrapped
               |> call_tool(:execute_sql, %{query: "SELECT $1", arguments: [42]})
               |> structured()

      assert row == ["SELECT $1", 42, "2026-12-18"]
    end

    test "a repo error is a tool error", %{wrapped: wrapped} do
      wrapped
      |> call_tool(:execute_sql, %{query: "SELECT boom"})
      |> assert_tool_error(~r/syntax error/)
    end

    test "names the repo in its arguments when the options don't", %{session: session} do
      assert %{num_rows: 2} =
               session
               |> call_tool(:execute_sql, %{
                 query: "SELECT 1",
                 repo: inspect(FakeRepo)
               })
               |> structured()
    end

    test "without a repo it errors cleanly", %{session: session} do
      session
      |> call_tool(:execute_sql, %{query: "SELECT 1"})
      |> assert_tool_error(~r/repo/)

      session
      |> call_tool(:execute_sql, %{query: "SELECT 1", repo: "No.Such.RepoAnywhere"})
      |> assert_tool_error(~r/repo/)
    end
  end
end
