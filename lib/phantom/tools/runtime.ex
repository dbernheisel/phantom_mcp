defmodule Phantom.Tools.Runtime do
  @moduledoc """
  Tools that let an agent look inside your running application: memory,
  processes, ETS tables, ports, supervision trees, short traces, and code
  evaluation. Mount the ones you want in your router as ordinary tools:

      tool :runtime_memory, Phantom.Tools.Runtime
      tool :runtime_processes, Phantom.Tools.Runtime

  Each comes with its description and schemas (see `Phantom.Tool.build/1`),
  so a bare declaration is enough. See the [Runtime Tools](runtime_tools.md)
  guide for which to mount where, and how to limit them to your staff.

  All of them except `runtime_eval` are read-only and collect metadata only:
  never process state, process dictionaries, ETS contents or message
  contents. Results are cut to a size and say so in `truncated` and `notes`.
  Collection runs at low priority, with a deadline, on this node or, when
  the call names them in `nodes`, on connected nodes over `:erpc`. A node that
  doesn't answer is reported in `errors` instead of failing the call.

  ## Options

  To change a limit, point the tool at a function of your own that passes
  options, and delegate `__phantom_tool__/1` to keep the descriptions and
  schemas:

      defmodule MyApp.MCP.Runtime do
        defdelegate __phantom_tool__(function), to: Phantom.Tools.Runtime

        def runtime_processes(args, session),
          do: Phantom.Tools.Runtime.runtime_processes(args, session, max_rows: 500)
      end

      # in the router
      tool :runtime_processes, MyApp.MCP.Runtime

  - `:max_rows` - rows returned at most. Default `100`.
  - `:max_bytes` - JSON size of the rows returned at most. Default `50_000`.
  - `:max_collect` - processes, tables, ports or children looked at per node
    at most. Default `100_000`.
  - `:timeout` - how long to wait for each node, in milliseconds, on top of
    any `window_ms`. Default `5_000`. For `runtime_eval`, how long the code
    may run. Default `30_000`.
  - `:max_window_ms` - the longest `window_ms` a call may ask for. Default
    `10_000`.
  - `:max_events` - trace events collected at most by `runtime_trace`.
    Default `10_000`.
  """

  alias Phantom.Tool.JSONSchema
  alias Phantom.Tools.Runtime.Collect
  alias Phantom.Tools.Runtime.Trace

  @defaults [
    max_rows: 100,
    max_bytes: 50_000,
    max_collect: 100_000,
    timeout: 5_000,
    max_window_ms: 10_000,
    max_events: 10_000
  ]

  @eval_timeout 30_000

  ## Tools

  @doc "Memory by category, counts against their limits, allocators, run queue and uptime."
  def runtime_memory(args, session, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    {window, notes} = window(args, opts)

    args
    |> on_nodes(opts, :memory, [window], window)
    |> reply(session, opts, notes)
  end

  @doc "Processes ranked, filtered or grouped."
  def runtime_processes(args, session, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)
    order_by = order_by(args["order_by"] || "memory", window)

    collect_opts = %{
      registered_name: args["registered_name"],
      initial_call: args["initial_call"],
      application: args["application"],
      group_by: args["group_by"] && field(args["group_by"]),
      order_by: order_by,
      limit: limit(args, opts),
      window_ms: window,
      max_collect: opts[:max_collect]
    }

    args
    |> on_nodes(opts, :processes, [collect_opts], window)
    |> sort(order_by)
    |> reply(session, opts, notes)
  end

  @doc "One process, by pid or registered name."
  def runtime_process(%{"process" => ref} = args, session, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)

    with {:ok, pid} <- resolve_process(ref, args["node"]),
         {:ok, row} <- process_info(pid, opts[:timeout]) do
      reply(%{rows: [row], total: 1, notes: [], errors: []}, session, opts, [])
    else
      {:error, message} -> {:reply, Phantom.Tool.error(message), session}
    end
  end

  @doc "ETS tables with their size and memory, never their contents."
  def runtime_ets(args, session, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)
    order_by = order_by(args["order_by"] || "memory", window)

    collect_opts = %{
      name: args["name"],
      order_by: order_by,
      limit: limit(args, opts),
      window_ms: window,
      max_collect: opts[:max_collect]
    }

    args
    |> on_nodes(opts, :ets, [collect_opts], window)
    |> sort(order_by)
    |> reply(session, opts, notes)
  end

  @doc "Ports and sockets with their owner, addresses and I/O counters."
  def runtime_ports(args, session, opts \\ []) do
    opts = merge(opts, args)
    order_by = field(args["order_by"] || "queue_size")

    collect_opts = %{
      name: args["name"],
      order_by: order_by,
      limit: limit(args, opts),
      max_collect: opts[:max_collect]
    }

    args
    |> on_nodes(opts, :ports, [collect_opts], 0)
    |> sort(order_by)
    |> reply(session, opts, [])
  end

  @doc "The applications' supervision trees."
  def runtime_supervisors(args, session, opts \\ []) do
    opts = merge(opts, args)

    collect_opts = %{
      application: args["application"],
      max_depth: args["max_depth"] || 10,
      limit: limit(args, opts),
      max_collect: opts[:max_collect],
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, :supervisors, [collect_opts], 0)
    |> reply(session, opts, [])
  end

  @doc "A short trace on this node: who sends to a process, calls per function, or a process's exits."
  def runtime_trace(%{"mode" => mode} = args, session, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    {window, notes} = window(Map.put_new(args, "window_ms", 1_000), opts)

    with {:ok, target} <- trace_target(mode, args),
         {:ok, %{rows: rows, capped: capped}} <-
           Trace.run(mode, target, window, opts[:max_events]) do
      notes = if capped, do: ["Stopped after #{opts[:max_events]} events." | notes], else: notes
      result = %{rows: rows, total: length(rows), notes: notes, errors: [], truncated: capped}
      reply(result, session, opts, [])
    else
      {:error, message} -> {:reply, Phantom.Tool.error(message), session}
    end
  end

  @doc "Evaluates Elixir code on this node and returns the result and its output."
  def runtime_eval(%{"code" => code}, session, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @eval_timeout)
    parent = self()
    ref = make_ref()
    pid = spawn_link(fn -> send(parent, {ref, evaluate(code)}) end)

    receive do
      {^ref, {:ok, result, output}} ->
        {:reply, Phantom.Tool.structured(%{result: result, output: output}), session}

      {^ref, {:error, message, output}} ->
        {:reply, Phantom.Tool.error(Enum.join([output, message], "")), session}
    after
      timeout ->
        Process.unlink(pid)
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)

        receive do
          {:DOWN, ^monitor, :process, _, _} -> :ok
        end

        {:reply, Phantom.Tool.error("The code timed out after #{timeout} ms and was stopped."),
         session}
    end
  end

  ## Specs

  @doc false
  def __phantom_tool__(:runtime_memory) do
    [
      description: """
      Memory of the running application by category (processes, binary, ETS, \
      code, atoms...), process, port, atom and ETS counts against their limits, \
      memory taken from the OS by the allocators against what is in use, the \
      run queue and uptime. With window_ms, also the change over that window.\
      """,
      read_only: true,
      input_schema: fields([nodes_field(), window_field()]),
      output_schema: rows_schema(%{memory: %{type: "object"}, process_count: int()})
    ]
  end

  def __phantom_tool__(:runtime_processes) do
    [
      description: """
      Processes ranked by memory, reductions or message queue length, \
      optionally filtered by registered name, initial call or application, or \
      grouped by one of those with counts and sums. With window_ms, ranks by \
      the change over that window (*_delta fields), which finds what is busy \
      or growing now.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:order_by, :string,
            enum: ~w[memory reductions message_queue_len],
            description: "What to rank by. Default memory."
          ),
          JSONSchema.build_field(:group_by, :string,
            enum: ~w[initial_call registered_name application],
            description: "Group processes by this field, with counts and sums."
          ),
          JSONSchema.build_field(:registered_name, :string,
            description: "Only processes whose registered name contains this."
          ),
          JSONSchema.build_field(:initial_call, :string,
            description: "Only processes whose initial call contains this, such as MyApp.Worker."
          ),
          JSONSchema.build_field(:application, :string,
            description: "Only processes of this application."
          ),
          limit_field(),
          window_field(),
          nodes_field()
        ]),
      output_schema: rows_schema(%{node: str()})
    ]
  end

  def __phantom_tool__(:runtime_process) do
    [
      description: """
      One process in detail: registered name, initial call, current function \
      and stacktrace (without arguments), status, links, monitors, ancestors, \
      supervisor, memory and message queue length. Never its state.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:process, :string,
            required: true,
            description: "A pid such as <0.123.0>, or a registered name such as MyApp.Worker."
          ),
          JSONSchema.build_field(:node, :string,
            description: "The node to look up a registered name on. Default this node."
          )
        ]),
      output_schema:
        rows_schema(%{pid: str(), initial_call: nullable_str(), current_stacktrace: strs()})
    ]
  end

  def __phantom_tool__(:runtime_ets) do
    [
      description: """
      ETS tables with their name, owner, type, protection, size and memory, \
      ranked by memory or size. Never their contents. With window_ms, also \
      size and memory changes over that window, which finds growing tables.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:order_by, :string,
            enum: ~w[memory size],
            description: "What to rank by. Default memory."
          ),
          JSONSchema.build_field(:name, :string,
            description: "Only tables whose name contains this."
          ),
          limit_field(),
          window_field(),
          nodes_field()
        ]),
      output_schema: rows_schema(%{name: str(), owner: str(), size: int(), memory: int()})
    ]
  end

  def __phantom_tool__(:runtime_ports) do
    [
      description: """
      Ports and sockets with their owner process, local and peer address, \
      queue size and I/O byte counters.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:order_by, :string,
            enum: ~w[queue_size input output],
            description: "What to rank by. Default queue_size."
          ),
          JSONSchema.build_field(:name, :string,
            description: "Only ports whose driver name contains this, such as tcp."
          ),
          limit_field(),
          nodes_field()
        ]),
      output_schema: rows_schema(%{name: str(), local_address: nullable_str()})
    ]
  end

  def __phantom_tool__(:runtime_supervisors) do
    [
      description: """
      The running applications' supervision trees: each supervisor's children \
      with their id, pid, type, status and depth.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:application, :string,
            description: "Only this application, such as my_app."
          ),
          JSONSchema.build_field(:max_depth, :integer,
            minimum: 0,
            description: "How deep to walk. Default 10."
          ),
          limit_field(),
          nodes_field()
        ]),
      output_schema: rows_schema(%{application: str(), depth: int()})
    ]
  end

  def __phantom_tool__(:runtime_trace) do
    [
      description: """
      A short trace on this node, one at a time. Mode messages_to counts who \
      sends messages to a process and what kind (never their contents). Mode \
      calls counts calls and time per function of a module. Mode exits reports \
      what a process starts, links to and how it exits.\
      """,
      read_only: true,
      input_schema:
        fields([
          JSONSchema.build_field(:mode, :string,
            required: true,
            enum: ~w[messages_to calls exits],
            description: "What to trace."
          ),
          JSONSchema.build_field(:process, :string,
            description: "For messages_to and exits: a pid or registered name."
          ),
          JSONSchema.build_field(:module, :string,
            description: "For calls: the module, such as MyApp.Repo."
          ),
          JSONSchema.build_field(:window_ms, :integer,
            minimum: 1,
            description: "How long to trace, in milliseconds. Default 1000."
          )
        ]),
      output_schema: rows_schema(%{node: str()})
    ]
  end

  def __phantom_tool__(:runtime_eval) do
    [
      description: """
      Evaluates Elixir code on this node and returns the inspected result and \
      anything it printed. It can change the running system. Prefer the other \
      runtime tools to look around.\
      """,
      read_only: false,
      destructive: true,
      input_schema:
        fields([
          JSONSchema.build_field(:code, :string, required: true, description: "Elixir code.")
        ]),
      output_schema: %{
        type: "object",
        required: [:result, :output],
        properties: %{result: str(), output: str()}
      }
    ]
  end

  def __phantom_tool__(_function), do: []

  defp fields(fields), do: JSONSchema.build_from_fields(fields)

  defp nodes_field do
    JSONSchema.build_field(:nodes, {:array, :string},
      description:
        ~s|Node names to look at, or ["all"] for every connected node. Default this node.|
    )
  end

  defp window_field do
    JSONSchema.build_field(:window_ms, :integer,
      minimum: 0,
      description: "Sample twice this many milliseconds apart and report the changes."
    )
  end

  defp limit_field do
    JSONSchema.build_field(:limit, :integer, minimum: 1, description: "Rows to return at most.")
  end

  defp rows_schema(row_properties) do
    %{
      type: "object",
      required: [:rows, :truncated, :notes, :errors],
      properties: %{
        rows: %{type: "array", items: %{type: "object", properties: row_properties}},
        truncated: %{type: "boolean"},
        notes: strs(),
        errors: %{
          type: "array",
          items: %{
            type: "object",
            required: [:node, :error],
            properties: %{node: str(), error: str()}
          }
        }
      }
    }
  end

  defp str, do: %{type: "string"}
  defp nullable_str, do: %{type: ["string", "null"]}
  defp int, do: %{type: "integer"}
  defp strs, do: %{type: "array", items: %{type: "string"}}

  ## Collection

  defp window(args, opts) do
    asked = args["window_ms"] || 0
    max = opts[:max_window_ms]

    if asked > max,
      do: {max, ["window_ms was cut to #{max}."]},
      else: {asked, []}
  end

  defp limit(args, opts), do: min(args["limit"] || opts[:max_rows], opts[:max_rows])

  # The options, with the call's `limit` as its row cap.
  defp merge(opts, args) do
    opts = Keyword.merge(@defaults, opts)
    Keyword.put(opts, :max_rows, limit(args, opts))
  end

  @fields Map.new(
            ~w[memory reductions message_queue_len size queue_size input output
               initial_call registered_name application]a,
            &{to_string(&1), &1}
          )

  # Argument values are checked against the schema's enum before they get here.
  defp field(name), do: Map.fetch!(@fields, name)

  defp order_by(name, 0), do: field(name)
  defp order_by(name, _window), do: Collect.delta_key(field(name))

  defp on_nodes(args, opts, function, function_args, window) do
    {nodes, errors} = resolve_nodes(args["nodes"])

    results =
      if nodes == [],
        do: [],
        else: :erpc.multicall(nodes, Collect, function, function_args, opts[:timeout] + window)

    nodes
    |> Enum.zip(results)
    |> Enum.reduce(%{rows: [], total: 0, notes: [], errors: errors}, fn
      {_node, {:ok, result}}, acc ->
        %{
          acc
          | rows: acc.rows ++ result.rows,
            total: acc.total + result.total,
            notes: Enum.uniq(acc.notes ++ result.notes)
        }

      {node, error}, acc ->
        %{acc | errors: acc.errors ++ [%{node: to_string(node), error: format_error(error)}]}
    end)
  end

  defp resolve_nodes(nil), do: {[node()], []}
  defp resolve_nodes([]), do: {[node()], []}
  defp resolve_nodes(["all"]), do: {[node() | Node.list()], []}

  defp resolve_nodes(names) do
    known = Map.new([node() | Node.list()], &{to_string(&1), &1})

    Enum.reduce(names, {[], []}, fn name, {nodes, errors} ->
      case known do
        %{^name => node} -> {nodes ++ [node], errors}
        _ -> {nodes, errors ++ [%{node: name, error: "not connected"}]}
      end
    end)
  end

  defp format_error({:error, {:erpc, reason}}), do: to_string(reason)

  defp format_error({:error, {:exception, reason, _stack}}),
    do: Exception.format_banner(:error, reason)

  defp format_error({kind, reason}), do: Exception.format_banner(kind, reason)

  defp sort(result, field),
    do: %{result | rows: Enum.sort_by(result.rows, &Map.get(&1, field, 0), :desc)}

  # Cuts the rows to the row and byte caps, then replies.
  defp reply(result, session, opts, notes) do
    limit = opts[:max_rows]
    rows = result.rows |> Enum.take(limit) |> Enum.map(&jsonify/1)
    {rows, bytes_cut?} = take_bytes(rows, opts[:max_bytes])
    shown = length(rows)
    truncated = Map.get(result, :truncated, false) or bytes_cut? or result.total > shown

    notes =
      if truncated,
        do: notes ++ result.notes ++ ["Showing #{shown} of #{result.total} rows."],
        else: notes ++ result.notes

    content = %{rows: rows, truncated: truncated, notes: notes, errors: result.errors}
    {:reply, Phantom.Tool.structured(content), session}
  end

  defp take_bytes(rows, max_bytes) do
    {kept, _size, cut?} =
      Enum.reduce_while(rows, {[], 1, false}, fn row, {kept, size, _cut?} ->
        size = size + byte_size(JSON.encode!(row)) + 1

        if size > max_bytes,
          do: {:halt, {kept, size, true}},
          else: {:cont, {[row | kept], size, false}}
      end)

    {Enum.reverse(kept), cut?}
  end

  @doc false
  # Makes a collected value safe to encode as JSON and to check against a
  # JSON schema: pids, ports and other terms become their inspected form.
  def jsonify(value) when value in [nil, true, false], do: value
  def jsonify(value) when is_number(value), do: value

  def jsonify(value) when is_atom(value) do
    string = Atom.to_string(value)
    if String.starts_with?(string, "Elixir."), do: inspect(value), else: string
  end

  def jsonify(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: inspect(value))

  def jsonify(value) when is_list(value), do: Enum.map(value, &jsonify/1)

  def jsonify(%_{} = value) do
    if String.Chars.impl_for(value), do: to_string(value), else: inspect(value)
  end

  def jsonify(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, jsonify(v)} end)
  def jsonify(value), do: inspect(value)

  ## Processes

  defp resolve_process(ref, node_name) do
    with :error <- parse_pid(ref),
         {:ok, name} <- existing_name(ref),
         {:ok, node} <- name_node(node_name) do
      case :erpc.call(node, Process, :whereis, [name]) do
        pid when is_pid(pid) -> {:ok, pid}
        nil -> {:error, "No process is registered as #{ref}."}
      end
    end
  end

  # Takes <0.123.0> or the inspected #PID<0.123.0>.
  defp parse_pid(ref) do
    ref = ref |> String.trim() |> String.trim_leading("#PID")
    {:ok, :erlang.list_to_pid(String.to_charlist(ref))}
  rescue
    ArgumentError -> :error
  end

  defp existing_name(ref) do
    ref = ref |> String.trim() |> String.trim_leading(":")

    candidates =
      if ref =~ ~r/^[A-Z]/, do: ["Elixir." <> ref, ref], else: [ref]

    Enum.find_value(candidates, {:error, "No process is registered as #{ref}."}, fn candidate ->
      try do
        {:ok, String.to_existing_atom(candidate)}
      rescue
        ArgumentError -> nil
      end
    end)
  end

  defp name_node(nil), do: {:ok, node()}

  defp name_node(name) do
    case resolve_nodes([name]) do
      {[node], []} -> {:ok, node}
      _ -> {:error, "The node #{name} isn't connected."}
    end
  end

  defp process_info(pid, timeout) do
    case :erpc.call(node(pid), Collect, :process, [pid], timeout) do
      nil -> {:error, "No process #{inspect(pid)} is running."}
      row -> {:ok, row}
    end
  catch
    kind, reason -> {:error, "Couldn't read #{inspect(pid)}: #{format_error({kind, reason})}"}
  end

  ## Trace

  defp trace_target("calls", %{"module" => module}) do
    with {:ok, module} <- existing_name(module),
         {:module, module} <- Code.ensure_loaded(module) do
      {:ok, module}
    else
      _ -> {:error, "No module #{module} is loaded."}
    end
  end

  defp trace_target("calls", _args), do: {:error, "Mode calls needs a module."}

  defp trace_target(_mode, %{"process" => ref}) do
    with {:ok, pid} <- resolve_process(ref, nil) do
      cond do
        node(pid) != node() -> {:error, "Traces run on this node only; #{ref} is on another."}
        not Process.alive?(pid) -> {:error, "No process #{ref} is running."}
        true -> {:ok, pid}
      end
    end
  end

  defp trace_target(mode, _args), do: {:error, "Mode #{mode} needs a process."}

  ## Eval

  defp evaluate(code) do
    {:ok, io} = StringIO.open("")
    Process.link(io)
    Process.group_leader(self(), io)

    try do
      {result, _binding} = Code.eval_string(code, [], file: "runtime_eval")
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
