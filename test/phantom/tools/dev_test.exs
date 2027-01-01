defmodule Phantom.Tools.DevTest do
  # Not async: these tests add and remove :logger handlers, and on OTP 27
  # :logger.get_handler_config/0 (called by capture_log's Logger.flush in other
  # async modules) raises when a handler goes away while it lists them.
  use ExUnit.Case, async: false

  require Logger

  alias Phantom.Tools.Dev
  alias Phantom.Tools.Dev.LogBuffer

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

  defmodule OtherRepo do
    def query(_sql, _params, _opts), do: {:ok, %{columns: ["other"], rows: [], num_rows: 0}}
  end

  defmodule LoggingRepo do
    require Logger

    def query(sql, _params, _opts) do
      Logger.error("LoggingRepo ran #{sql}")
      {:ok, %{columns: [], rows: [], num_rows: 0}}
    end
  end

  # Stands in for a Phoenix endpoint whose app configures its Ecto repos.
  defmodule ReposEndpoint do
    def config(:otp_app), do: :phantom_dev_test
  end

  defmodule MultiRepoRouter do
    use Phantom.Router, name: "DevRepos", vsn: "1.0"

    mount_dev_tools only: [:execute_sql],
                    repo: [Phantom.Tools.DevTest.FakeRepo, Phantom.Tools.DevTest.OtherRepo]
  end

  defmodule Router do
    use Phantom.Router, name: "Dev", vsn: "1.0"

    mount_dev_tools()
  end

  defmodule RepoRouter do
    use Phantom.Router, name: "DevRepo", vsn: "1.0"

    mount_dev_tools only: [:execute_sql], repo: Phantom.Tools.DevTest.FakeRepo, max_rows: 1
  end

  defmodule BriefRouter do
    use Phantom.Router, name: "DevBrief", vsn: "1.0"

    mount_dev_tools only: [execute_code: [timeout: 100]]
  end

  # Stand in for Phoenix endpoints. The code reloader asks an endpoint which
  # apps to recompile; none, so reloading compiles nothing.
  defmodule ReloadingEndpoint do
    def config(:code_reloader), do: true
    def config(:reloadable_compilers), do: [:elixir]

    def config(:reloadable_apps) do
      if pid = Process.whereis(Phantom.Tools.DevTest.ReloadWatcher), do: send(pid, :reloaded)
      []
    end
  end

  defmodule NotReloadingEndpoint do
    def config(:code_reloader), do: false
  end

  defmodule ReloadRouter do
    use Phantom.Router, name: "DevReload", vsn: "1.0"

    mount_dev_tools only: [:execute_code],
                    endpoint: Phantom.Tools.DevTest.ReloadingEndpoint
  end

  import ExUnit.CaptureIO
  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    Phantom.Test.start(router: RepoRouter)
    Phantom.Test.start(router: MultiRepoRouter)
    {:ok, session: build_session(Router), repo_session: build_session(RepoRouter)}
  end

  defp logs(args, buffer) do
    args = Map.new(args, fn {key, value} -> {to_string(key), value} end)
    {:reply, result, _session} = Dev.get_logs(args, nil, buffer: buffer)
    structured(result)
  end

  defp text(%{content: [%{type: :text, text: text} | _]}), do: text
  defp structured(%{structuredContent: content}), do: content
  defp structured(other), do: flunk("expected structured content, got: #{inspect(other)}")

  test "declarations list with a description and input schema" do
    for tool <- Router.__phantom__(:info).tools do
      assert is_binary(tool.description) and tool.description != ""
      assert tool.input_schema
    end
  end

  test "mounts every development tool" do
    assert Router.__phantom__(:info).tools |> Enum.map(& &1.name) |> Enum.sort() ==
             ~w[execute_code execute_sql get_docs get_logs get_source_location]
  end

  test "only running code and SQL can change something" do
    assert ~w[execute_code execute_sql] ==
             for(
               %{annotations: %{read_only_hint: false, destructive_hint: true}} = tool <-
                 Router.__phantom__(:info).tools,
               do: tool.name
             )
             |> Enum.sort()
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

    @tag :tmp_dir
    test "finds a module that isn't loaded yet", %{session: session, tmp_dir: tmp_dir} do
      segment = "NotLoadedYetDevTest"
      module = String.to_atom("Elixir.Phantom.#{segment}")

      contents =
        quote do
          @compile {:debug_info, true}
          def hello, do: :world
        end

      {:module, ^module, beam, _} = Module.create(module, contents, __ENV__)

      File.write!(Path.join(tmp_dir, "#{module}.beam"), beam)
      Code.prepend_path(tmp_dir)

      on_exit(fn ->
        :code.purge(module)
        :code.delete(module)
        Code.delete_path(tmp_dir)
      end)

      for reference <- ["Phantom.#{segment}", "Phantom.#{segment}.hello/0"] do
        :code.purge(module)
        :code.delete(module)
        refute :code.is_loaded(module)
        assert_raise ArgumentError, fn -> String.to_existing_atom(segment) end

        assert %{locations: [%{file: file}]} =
                 session
                 |> call_tool(:get_source_location, %{reference: reference})
                 |> structured()

        assert String.ends_with?(file, "dev_test.exs")
      end
    end

    test "an unknown function is a tool error", %{session: session} do
      session
      |> call_tool(:get_source_location, %{reference: "Phantom.Cache.no_such_function_anywhere/1"})
      |> assert_tool_error(~r/No module or function/)
    end

    test "finds an operator", %{session: session} do
      assert %{locations: [%{function: "+/2"} | _]} =
               session
               |> call_tool(:get_source_location, %{reference: "Kernel.+/2"})
               |> structured()
    end

    test "finds a dependency's folder", %{session: session} do
      assert %{locations: [%{file: folder}]} =
               session
               |> call_tool(:get_source_location, %{reference: "dep:plug"})
               |> structured()

      assert Path.basename(folder) == "plug"
      assert File.exists?(Path.join(folder, "lib/plug/conn.ex"))
    end

    test "an unknown dependency is a tool error", %{session: session} do
      session
      |> call_tool(:get_source_location, %{reference: "dep:no_such_dep_anywhere"})
      |> assert_tool_error(~r/no_such_dep_anywhere/)
    end
  end

  describe "get_logs" do
    @describetag :capture_log

    setup %{test: test} do
      start_supervised!({LogBuffer, name: test, max_lines: 5})
      :ok
    end

    test "returns lines logged after it starts, newest last",
         %{test: test} do
      marker = "marker #{inspect(test)}"
      Logger.error("#{marker} one")
      Logger.warning("#{marker} two")

      assert %{lines: lines} =
               logs(%{grep: marker}, test)

      assert [%{level: "error", message: message_one}, %{level: "warning", message: message_two}] =
               lines

      assert message_one =~ "one" and message_two =~ "two"
    end

    test "filters by level", %{test: test} do
      marker = "marker #{inspect(test)}"
      Logger.error("#{marker} bad")
      Logger.warning("#{marker} meh")

      assert %{lines: [%{level: "error"}]} =
               logs(%{grep: marker, level: "error"}, test)
    end

    test "filters by regex, ignoring case", %{test: test} do
      marker = "marker #{inspect(test)}"
      Logger.error("#{marker} a1")
      Logger.error("#{marker} b2")

      assert %{lines: [%{message: message}]} = logs(%{grep: marker, regex: "A\\d"}, test)
      assert message =~ "a1"
    end

    test "an invalid regex is a tool error", %{test: test} do
      Dev.get_logs(%{"regex" => "("}, nil, buffer: test)
      |> elem(1)
      |> assert_tool_error(~r/regex/i)
    end

    test "leaves out what Phantom logs", %{test: test} do
      marker = "marker #{inspect(test)}"
      Phantom.Deprecation.pubsub(marker, :some_pubsub)
      Logger.error("#{marker} kept")

      assert %{lines: [%{message: message}]} = logs(%{grep: marker}, test)
      assert message =~ "kept"
    end

    test "leaves out what a built-in tool logs while it runs", %{session: session, test: test} do
      marker = "marker #{inspect(test)}"

      session
      |> call_tool(:execute_sql, %{query: marker, repo: inspect(LoggingRepo)})
      |> structured()

      Dev.execute_code(
        %{"code" => ~s|require Logger; Logger.error("#{marker} eval")|},
        session
      )

      Logger.error("#{marker} kept")

      assert %{lines: [%{message: message}]} = logs(%{grep: marker}, test)
      assert message =~ "kept"
    end

    test "keeps no more than its cap", %{test: test} do
      marker = "marker #{inspect(test)}"
      for n <- 1..20, do: Logger.error("#{marker} #{n}")

      assert %{lines: lines} = logs(%{tail: 100}, test)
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
    test "runs through the repo the options name", %{repo_session: repo_session} do
      assert %{columns: ["sql", "param", "at"], rows: [row], num_rows: 2, truncated: true} =
               repo_session
               |> call_tool(:execute_sql, %{query: "SELECT $1", arguments: [42]})
               |> structured()

      assert row == ["SELECT $1", 42, "2026-12-18"]
    end

    test "a repo error is a tool error", %{repo_session: repo_session} do
      repo_session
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

    test "with several repos, uses the first unless the call names another" do
      session = build_session(MultiRepoRouter)

      assert %{columns: ["sql" | _]} =
               session |> call_tool(:execute_sql, %{query: "SELECT 1"}) |> structured()

      assert %{columns: ["other"]} =
               session
               |> call_tool(:execute_sql, %{query: "SELECT 1", repo: inspect(OtherRepo)})
               |> structured()
    end

    test "a call can't name a repo the options don't list" do
      MultiRepoRouter
      |> build_session()
      |> call_tool(:execute_sql, %{query: "SELECT 1", repo: "MyApp.SecretRepo"})
      |> assert_tool_error(~r/MyApp.SecretRepo isn't one of/)
    end

    test "without a repo it uses the first of the Phoenix app's repos", %{session: session} do
      Application.put_env(:phantom_dev_test, :ecto_repos, [OtherRepo, FakeRepo])
      on_exit(fn -> Application.delete_env(:phantom_dev_test, :ecto_repos) end)

      assert %{columns: ["other"]} =
               %{session | endpoint: ReposEndpoint}
               |> call_tool(:execute_sql, %{query: "SELECT 1"})
               |> structured()
    end

    test "tells how to read UUIDs" do
      tool = Enum.find(Router.__phantom__(:info).tools, &(&1.name == "execute_sql"))
      assert tool.description =~ "UUID"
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

  describe "execute_code" do
    test "returns the result and captured output", %{session: session} do
      assert %{result: ":done", output: "hello\n"} =
               session
               |> call_tool(:execute_code, %{code: ~s|IO.puts("hello"); :done|})
               |> structured()
    end

    test "a raise is a tool error", %{session: session} do
      session
      |> call_tool(:execute_code, %{code: ~s|raise "nope"|})
      |> assert_tool_error(~r/RuntimeError.*nope/s)
    end

    test "a timeout is a tool error and kills the evaluation", %{test: test} do
      name = :"#{test}"

      Phantom.Test.start(router: BriefRouter)

      BriefRouter
      |> build_session()
      |> call_tool(:execute_code, %{
        code: "Process.register(self(), #{inspect(name)}); Process.sleep(:infinity)"
      })
      |> assert_tool_error(~r/timed out/)

      refute Process.whereis(name)
    end

    @tag :capture_log
    test "a crash in a linked process is a tool error", %{session: session} do
      session
      |> call_tool(:execute_code, %{
        code: ~S{Task.async(fn -> raise "linked" end) |> Task.await()}
      })
      |> assert_tool_error(~r/linked/)
    end

    test "stops the evaluation when its caller exits", %{session: session} do
      test_pid = :erlang.pid_to_list(self())

      code = """
      send(:erlang.list_to_pid(#{inspect(test_pid)}), {:evaluating, self()})
      Process.sleep(:infinity)
      """

      caller = spawn(fn -> Dev.execute_code(%{"code" => code}, session) end)
      assert_receive {:evaluating, evaluation}, 1_000
      ref = Process.monitor(evaluation)

      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^ref, :process, ^evaluation, :killed}, 1_000
    end

    test "killing its own process is a tool error", %{session: session} do
      session
      |> call_tool(:execute_code, %{code: "Process.exit(self(), :kill)"})
      |> assert_tool_error(~r/killed/)
    end

    test "reloads code through the endpoint's code reloader first" do
      Phantom.Test.start(router: ReloadRouter)
      Process.register(self(), Phantom.Tools.DevTest.ReloadWatcher)

      # Phoenix warns that this project has no Phoenix.CodeReloader listener.
      capture_io(:stderr, fn ->
        assert %{result: "2"} =
                 ReloadRouter
                 |> build_session()
                 |> call_tool(:execute_code, %{code: "1 + 1"})
                 |> structured()
      end)

      assert_received :reloaded
    end

    test "doesn't reload when the endpoint has no code reloader", %{session: session} do
      assert %{result: "2"} =
               %{session | endpoint: NotReloadingEndpoint}
               |> call_tool(:execute_code, %{code: "1 + 1"})
               |> structured()
    end
  end
end
