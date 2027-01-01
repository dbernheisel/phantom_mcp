defmodule Phantom.Tools.Dev do
  @moduledoc """
  Tools for an agent working on your application in development: docs and
  source locations for any loaded module, recent logs, SQL through your
  Ecto repo, and Elixir code. Mount them in your router, in development only,
  since they run any SQL and code, with `Phantom.Router.mount_dev_tools/1`:

      if Mix.env() == :dev do
        mount_dev_tools repo: MyApp.Repo
      end

  `get_logs` needs `Phantom.Tools.Dev.LogBuffer` in your supervision tree.
  `execute_sql` runs through the repo you pass as an option, or else the one
  the call names, or else the first of the Phoenix app's `:ecto_repos`;
  Phantom doesn't depend on Ecto.

  See the [Runtime Tools](runtime_tools.md) guide.

  ## Options

  - `:repo` - for `execute_sql`, the Ecto repo to use, or a list of them.
    With a list, the call picks one by name and gets the first if it names
    none. When it's set, the call can't name a repo it doesn't list. Without
    it, the call names any loaded repo, or names none and gets the first of
    the `:ecto_repos` of the Phoenix endpoint's app.
  - `:endpoint` - the Phoenix endpoint whose app's `:ecto_repos` `execute_sql`
    falls back to, and whose code reloader recompiles changed code before
    `execute_code` runs. Default: the endpoint serving the request.
  - `:max_rows` - for `execute_sql`, rows returned at most. Default `100`.
  - `:timeout` - for `execute_code`, how long the code may run, in
    milliseconds. Default `30_000`.
  - `:buffer` - for `get_logs`, the name of the `Phantom.Tools.Dev.LogBuffer`.
  """

  @compile {:no_warn_undefined, Phoenix.CodeReloader}

  alias Phantom.Tools.Dev.LogBuffer
  alias Phantom.Tools.Runtime

  @code_timeout to_timeout(second: 30)

  ## Tools

  @doc "Documentation for a module or function."
  def get_docs(%{"reference" => reference}, session, _opts \\ []) do
    with {:ok, module, function, arity} <- parse_reference(reference),
         {:ok, docs} <- fetch_docs(module) do
      case format_docs(docs, module, function, arity) do
        "" -> error("No docs for #{reference}.", session)
        text -> {:reply, Phantom.Tool.text(text), session}
      end
    else
      {:error, message} -> error(message, session)
    end
  end

  @doc """
  The file and line where a module or function is defined, or with
  `dep:name`, the folder of a dependency.
  """
  def get_source_location(args, session, opts \\ [])

  def get_source_location(%{"reference" => "dep:" <> name}, session, _opts) do
    case dependency_folder(name) do
      {:ok, folder} ->
        location = %{file: folder, line: nil, function: nil}
        {:reply, Phantom.Tool.structured(%{locations: [location]}), session}

      {:error, message} ->
        error(message, session)
    end
  end

  def get_source_location(%{"reference" => reference}, session, _opts) do
    with {:ok, module, function, arity} <- parse_reference(reference),
         {:ok, locations} <- locations(module, function, arity) do
      case locations do
        [] -> error("No function #{reference} in #{inspect(module)}.", session)
        locations -> {:reply, Phantom.Tool.structured(%{locations: locations}), session}
      end
    else
      {:error, message} -> error(message, session)
    end
  end

  @doc "Recent log lines from `Phantom.Tools.Dev.LogBuffer`."
  def get_logs(args, session, opts \\ []) do
    buffer = Keyword.get(opts, :buffer, LogBuffer)

    with {:ok, regex} <- compile_regex(args["regex"]),
         {:ok, lines} <- buffered_lines(buffer) do
      lines =
        lines
        |> Enum.filter(&level?(&1.level, args["level"]))
        |> Enum.filter(&grep?(&1.message, args["grep"]))
        |> Enum.filter(&regex?(&1.message, regex))
        |> Enum.take(-(args["tail"] || 50))
        |> Enum.map(&log_line/1)

      {:reply, Phantom.Tool.structured(%{lines: lines}), session}
    else
      {:error, message} -> error(message, session)
    end
  end

  @doc "Runs SQL through an Ecto repo."
  def execute_sql(%{"query" => query} = args, session, opts \\ []) do
    max_rows = Keyword.get(opts, :max_rows, 100)

    endpoint = opts[:endpoint] || session.endpoint

    with {:ok, repo} <- repo(opts[:repo], args["repo"], endpoint),
         {:ok, result} <-
           LogBuffer.unbuffered(fn -> query(repo, query, args["arguments"] || []) end) do
      rows = result.rows || []

      content = %{
        columns: result.columns || [],
        rows: rows |> Enum.take(max_rows) |> Runtime.jsonify(),
        num_rows: result.num_rows,
        truncated: length(rows) > max_rows
      }

      {:reply, Phantom.Tool.structured(content), session}
    else
      {:error, message} -> error(message, session)
    end
  end

  @doc """
  Evaluates Elixir code on this node and returns the result and its output.
  When the endpoint has a code reloader, changed code is recompiled first.
  """
  def execute_code(%{"code" => code}, session, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @code_timeout)

    case reload(opts[:endpoint] || session.endpoint) do
      :ok ->
        {:reply, evaluate(code, timeout), session}

      {:error, output} ->
        error("The code didn't compile, so nothing ran.\n\n" <> output, session)
    end
  end

  ## Declarations

  @doc false
  # The tool declarations that `Phantom.Router.mount_dev_tools/1` expands.
  def __tools__ do
    reference =
      quote do
        field :reference, :string,
          required: true,
          description: "A module, Module.function or Module.function/arity."
      end

    [
      get_docs:
        quote do
          tool :get_docs,
            description: """
            Documentation for a module or function in this application or any of \
            its dependencies, for the versions loaded. Takes a reference such as \
            MyApp.Accounts, MyApp.Accounts.get_user or MyApp.Accounts.get_user/1, \
            or :lists.reverse/1 for Erlang.\
            """,
            read_only: true do
            unquote(reference)
          end
        end,
      get_source_location:
        quote do
          tool :get_source_location,
            description: """
            The file and line where a module or function is defined, in this \
            application or any of its dependencies. Takes a reference such as \
            MyApp.Accounts or MyApp.Accounts.get_user/1. Use it instead of searching \
            for a definition. For the folder of a dependency, pass dep: and its \
            name, such as dep:plug.\
            """,
            read_only: true,
            output_schema: %{
              type: "object",
              required: [:locations],
              properties: %{
                locations: %{
                  type: "array",
                  items: %{
                    type: "object",
                    required: [:file],
                    properties: %{
                      file: %{type: "string"},
                      line: %{type: ["integer", "null"]},
                      function: %{type: ["string", "null"]}
                    }
                  }
                }
              }
            } do
            field :reference, :string,
              required: true,
              description:
                "A module, Module.function, Module.function/arity, or dep:name for a dependency."
          end
        end,
      get_logs:
        quote do
          tool :get_logs,
            description: """
            Recent log lines from the running application, oldest first: what \
            happened during a request, errors and warnings. Filter by level and text.\
            """,
            read_only: true,
            output_schema: %{
              type: "object",
              required: [:lines],
              properties: %{
                lines: %{
                  type: "array",
                  items: %{
                    type: "object",
                    required: [:time, :level, :message],
                    properties: %{
                      time: %{type: "string"},
                      level: %{type: "string"},
                      message: %{type: "string"},
                      module: %{type: ["string", "null"]}
                    }
                  }
                }
              }
            } do
            field :level, :string,
              enum: ~w[emergency alert critical error warning notice info debug],
              description: "Only lines at this level or more severe."

            field :grep, :string, description: "Only lines containing this text, ignoring case."

            field :regex, :string,
              description: "Only lines matching this regular expression, ignoring case."

            field :tail, :integer,
              minimum: 1,
              description: "The newest lines to return at most. Default 50."
          end
        end,
      execute_sql:
        quote do
          tool :execute_sql,
            description: """
            Runs a SQL query through the application's Ecto repo and returns the \
            columns and rows. Pass values as arguments ($1, $2... or ?, depending on \
            the database) rather than in the query. It can change data. Values come \
            back as the database driver returns them: a UUID is 16 raw bytes, so cast \
            it in the query, such as id::text in PostgreSQL or BIN_TO_UUID(id) in MySQL.\
            """,
            read_only: false,
            destructive: true,
            input_schema: %{
              type: "object",
              required: [:query],
              properties: %{
                query: %{type: "string", description: "The SQL query."},
                arguments: %{type: "array", description: "Values for the query's parameters."},
                repo: %{
                  type: "string",
                  description:
                    "The Ecto repo module to use, such as MyApp.Repo. Without it, the app's first repo."
                }
              }
            },
            output_schema: %{
              type: "object",
              required: [:columns, :rows, :truncated],
              properties: %{
                columns: %{type: "array", items: %{type: "string"}},
                rows: %{type: "array", items: %{type: "array"}},
                num_rows: %{type: ["integer", "null"]},
                truncated: %{type: "boolean"}
              }
            }
        end,
      execute_code:
        quote do
          tool :execute_code,
            description: """
            Evaluates Elixir code on this node and returns the inspected result and \
            anything it printed. It can change the running system. Prefer the \
            other tools to look around.\
            """,
            read_only: false,
            destructive: true,
            output_schema: %{
              type: "object",
              required: [:result, :output],
              properties: %{result: %{type: "string"}, output: %{type: "string"}}
            } do
            field :code, :string, required: true, description: "Elixir code."
          end
        end
    ]
  end

  defp error(message, session), do: {:reply, Phantom.Tool.error(message), session}

  ## References

  # Parses Module, Module.fun, Module.fun/arity and the Erlang :mod forms
  # without creating atoms. Names stay strings until they're looked up: the parts
  # of an alias may not be atoms, and a function's name may not be one until its
  # module is loaded.
  defp parse_reference(reference) do
    case Code.string_to_quoted(reference, static_atoms_encoder: fn name, _meta -> {:ok, name} end) do
      {:ok, {:/, _, [call, arity]}} when is_integer(arity) -> parse_call(call, arity, reference)
      {:ok, quoted} -> parse_call(quoted, nil, reference)
      {:error, _} -> {:error, "No module or function #{reference} is loaded."}
    end
  end

  defp parse_call({{:., _, [module, function]}, _, []}, arity, reference)
       when is_atom(function) or is_binary(function) do
    with {:ok, module} <- module(module, reference),
         {:ok, function} <- function(function, reference),
         do: {:ok, module, function, arity}
  end

  defp parse_call(module, nil, reference) do
    with {:ok, module} <- module(module, reference), do: {:ok, module, nil, nil}
  end

  defp parse_call(_quoted, _arity, reference),
    do: {:error, "#{reference} isn't a module or function reference."}

  defp module({:__aliases__, _, parts}, reference) do
    parts |> Module.safe_concat() |> loaded(reference)
  rescue
    ArgumentError -> {:error, "No module #{reference} is loaded."}
  end

  defp module(name, reference) when is_binary(name) do
    name |> String.to_existing_atom() |> loaded(reference)
  rescue
    ArgumentError -> {:error, "No module #{reference} is loaded."}
  end

  defp module(_quoted, reference),
    do: {:error, "#{reference} isn't a module or function reference."}

  # An operator is already an atom.
  defp function(name, _reference) when is_atom(name), do: {:ok, name}

  defp function(name, reference) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> {:error, "No module or function #{reference} is loaded."}
  end

  defp loaded(module, reference) do
    case Code.ensure_loaded(module) do
      {:module, module} -> {:ok, module}
      {:error, _} -> {:error, "No module #{reference} is loaded."}
    end
  end

  ## Dependencies

  defp dependency_folder(name) do
    with {:ok, deps} <- mix_deps(),
         {_app, folder} <- Enum.find(deps, fn {app, _folder} -> Atom.to_string(app) == name end) do
      {:ok, folder}
    else
      nil -> {:error, "No dependency #{name} in this project."}
      {:error, _message} = error -> error
    end
  end

  defp mix_deps do
    if Code.ensure_loaded?(Mix.Project) and Mix.Project.get(),
      do: {:ok, Mix.Project.deps_paths()},
      else: {:error, "Finding a dependency needs Mix, which this node doesn't run."}
  end

  ## Docs

  defp fetch_docs(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, "text/markdown", _, _, _} = docs ->
        {:ok, docs}

      {:docs_v1, _, _, format, _, _, _} ->
        {:error, "The docs for #{inspect(module)} are in #{format}, which this tool can't show."}

      {:error, _} ->
        {:error, "#{inspect(module)} has no docs."}
    end
  end

  defp format_docs({:docs_v1, _, _, _, moduledoc, _, docs}, module, nil, nil) do
    functions =
      for {{kind, name, arity}, _, _, doc, _} <- Enum.sort(docs),
          kind in [:function, :macro],
          doc != :hidden,
          do: "- #{name}/#{arity}"

    [
      "# #{inspect(module)}",
      doc_text(moduledoc),
      if(functions != [], do: "## Functions and macros\n\n" <> Enum.join(functions, "\n"))
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp format_docs({:docs_v1, _, _, _, _, _, docs}, module, function, arity) do
    docs
    |> Enum.filter(fn {{kind, name, doc_arity}, _, _, doc, _} ->
      kind in [:function, :macro, :callback, :type] and name == function and
        arity in [nil, doc_arity] and doc != :hidden
    end)
    |> Enum.map_join("\n\n", fn {{kind, name, doc_arity}, _, signatures, doc, meta} ->
      signature =
        case signatures do
          [_ | _] -> Enum.map_join(signatures, "\n", &"#{inspect(module)}.#{&1}")
          [] -> "#{inspect(module)}.#{name}/#{doc_arity}"
        end

      [
        "# #{signature}",
        "#{kind}",
        if(meta[:deprecated], do: "Deprecated: #{meta[:deprecated]}"),
        doc_text(doc)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n\n")
    end)
  end

  defp doc_text(%{"en" => text}), do: text
  defp doc_text(_), do: nil

  ## Source

  # Lines come from the debug info, which has the line of each definition,
  # or else from the docs chunk, which has the line of its docs.
  defp locations(module, function, arity) do
    case elixir_debug_info(module) do
      {:ok, info} -> {:ok, debug_info_locations(info, function, arity)}
      :error -> docs_locations(module, function, arity)
    end
  end

  defp elixir_debug_info(module) do
    with {_module, beam, _file} <- :code.get_object_code(module),
         {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(beam, [:debug_info]),
         {:ok, info} <- backend.debug_info(:elixir_v1, module, data, []) do
      {:ok, info}
    else
      _ -> :error
    end
  end

  defp debug_info_locations(info, nil, nil),
    do: [%{file: info.file, line: line(info.anno), function: nil}]

  defp debug_info_locations(info, function, arity) do
    for {{name, definition_arity}, kind, meta, _clauses} <- Enum.sort(info.definitions),
        kind in [:def, :defmacro],
        name == function and arity in [nil, definition_arity] do
      %{file: info.file, line: meta[:line], function: "#{name}/#{definition_arity}"}
    end
  end

  defp docs_locations(module, function, arity) do
    case module.module_info(:compile)[:source] do
      nil ->
        {:error, "The source of #{inspect(module)} isn't recorded."}

      source ->
        file = to_string(source)

        locations =
          case Code.fetch_docs(module) do
            {:docs_v1, anno, _, _, _, _, _} when is_nil(function) ->
              [%{file: file, line: line(anno), function: nil}]

            {:docs_v1, _, _, _, _, _, docs} ->
              for {{kind, name, doc_arity}, anno, _, _, _} <- docs,
                  kind in [:function, :macro],
                  name == function and arity in [nil, doc_arity] do
                %{file: file, line: line(anno), function: "#{name}/#{doc_arity}"}
              end

            _ ->
              if function, do: [], else: [%{file: file, line: nil, function: nil}]
          end

        {:ok, locations}
    end
  end

  defp line(anno) do
    case :erl_anno.line(anno) do
      0 -> nil
      line -> line
    end
  end

  ## Logs

  defp level?(_level, nil), do: true

  defp level?(level, minimum),
    do: :logger.compare_levels(level, String.to_existing_atom(minimum)) != :lt

  defp grep?(_message, nil), do: true
  defp grep?(message, text), do: String.contains?(String.downcase(message), String.downcase(text))

  defp regex?(_message, nil), do: true
  defp regex?(message, regex), do: Regex.match?(regex, message)

  defp compile_regex(nil), do: {:ok, nil}

  defp compile_regex(source) do
    case Regex.compile(source, "iu") do
      {:ok, regex} -> {:ok, regex}
      {:error, {reason, at}} -> {:error, "The regex #{source} is invalid: #{reason} at #{at}."}
    end
  end

  defp buffered_lines(buffer) do
    with :error <- LogBuffer.lines(buffer) do
      {:error,
       "No logs are being kept. Add Phantom.Tools.Dev.LogBuffer to your " <>
         "application's supervision tree to keep them."}
    end
  end

  defp log_line(line) do
    %{
      time: line.time |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601(),
      level: to_string(line.level),
      message: line.message,
      module: line.module
    }
  end

  ## SQL

  defp repo(nil, nil, endpoint) do
    case phoenix_repos(endpoint) do
      [repo | _] -> {:ok, repo}
      [] -> repo(nil, nil)
    end
  end

  defp repo(repos, name, _endpoint), do: repo(repos, name)

  defp phoenix_repos(nil), do: []

  defp phoenix_repos(endpoint),
    do: Application.get_env(endpoint.config(:otp_app), :ecto_repos, [])

  defp repo(nil, nil),
    do: {:error, "Name the Ecto repo to use, such as MyApp.Repo, in the repo argument."}

  defp repo(nil, name) do
    with {:ok, repo, nil, nil} <- parse_reference(name),
         true <- function_exported?(repo, :query, 3) do
      {:ok, repo}
    else
      _ -> {:error, "No Ecto SQL repo #{name} is loaded."}
    end
  end

  defp repo(repo, name) when is_atom(repo), do: repo([repo], name)
  defp repo([first | _], nil), do: {:ok, first}

  defp repo(repos, name) when is_list(repos) do
    case Enum.find(repos, &(inspect(&1) == name or Atom.to_string(&1) == name)) do
      nil ->
        {:error,
         "#{name} isn't one of the repos this tool may use: " <>
           Enum.map_join(repos, ", ", &inspect/1) <> "."}

      repo ->
        {:ok, repo}
    end
  end

  defp query(repo, query, arguments) do
    case repo.query(query, arguments, []) do
      {:ok, result} -> {:ok, result}
      {:error, %{__exception__: true} = exception} -> {:error, Exception.message(exception)}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  ## Code

  defp reload(nil), do: :ok

  defp reload(endpoint) do
    if endpoint.config(:code_reloader), do: Phoenix.CodeReloader.reload(endpoint), else: :ok
  end

  # Monitored rather than linked, so the code can crash or kill its own
  # process without taking the caller down.
  defp evaluate(code, timeout) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {self(), LogBuffer.unbuffered(fn -> evaluate(code) end)})
      end)

    stop_with_caller(pid, parent)

    receive do
      {^pid, {:ok, result, output}} ->
        Process.demonitor(monitor, [:flush])
        Phantom.Tool.structured(%{result: result, output: output})

      {^pid, {:error, message, output}} ->
        Process.demonitor(monitor, [:flush])
        Phantom.Tool.error(output <> message)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        Phantom.Tool.error("The code's process exited: " <> Exception.format_exit(reason))
    after
      timeout ->
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
        end

        Phantom.Tool.error("The code timed out after #{timeout} ms and was stopped.")
    end
  end

  # Without a link, the evaluation would outlive a caller that exits first,
  # such as when the client cancels the request.
  defp stop_with_caller(pid, caller) do
    spawn(fn ->
      caller_monitor = Process.monitor(caller)
      evaluation_monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^caller_monitor, :process, _, _} -> Process.exit(pid, :kill)
        {:DOWN, ^evaluation_monitor, :process, _, _} -> :ok
      end
    end)
  end

  defp evaluate(code) do
    {:ok, io} = StringIO.open("")
    Process.link(io)
    Process.group_leader(self(), io)

    try do
      {result, _binding} = Code.eval_string(code, [], file: "execute_code")
      {:ok, inspect(result, pretty: true, limit: 100, printable_limit: 4_096), output(io)}
    catch
      kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__), output(io)}
    end
  end

  defp output(io) do
    {_input, output} = StringIO.contents(io)
    output
  end
end
