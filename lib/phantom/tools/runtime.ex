defmodule Phantom.Tools.Runtime do
  @moduledoc """
  Tools that let an agent look inside your running application: versions and
  loaded applications, memory, the machine's CPU, memory, swap and disks,
  processes, ETS, DETS and Mnesia tables, ports, supervision trees, database
  connection pools and statistics, short traces, recent errors, a Phoenix application's
  endpoints, routes, LiveViews, channels and PubSub topics, timings from
  telemetry, your own `Telemetry.Metrics`, Oban's queues and jobs, Broadway's
  pipelines, and code evaluation. Mount them in your router with
  `Phantom.Router.mount_runtime_tools/1`:

      mount_runtime_tools only: [:runtime_memory, :runtime_processes]

  See the [Runtime Tools](runtime_tools.md) guide for which to mount where,
  and how to limit them to your staff.

  All of them except `runtime_eval` are read-only and collect metadata only:
  never process state, process dictionaries, what's in a table or message
  contents, except that `runtime_phoenix` reads the state of a few
  LiveViews to report the names and sizes of their assigns, never their
  values (see `:max_assigns`). `runtime_db_pool` reads only who holds and
  who waits for a DBConnection pool's connections, how many it has, and
  the pool's connection module, never the connections' state.
  `runtime_oban` queries Oban's jobs table, but never returns a job's args,
  meta or error messages. `runtime_broadway` never returns a message, its data or
  its metadata, or a pipeline's context. `runtime_db_stats` queries the statistics your
  database keeps, and leaves out the SQL in them unless you set `:sql_text`.
  A process's label is returned as it is, so don't put a secret in one. Only the ID
  in the label of a Phoenix socket is masked, as it can be a login token.
  `runtime_system` returns environment variables only when you name them in
  `:env_keys`. `runtime_os` reads OTP's `os_mon`, and never starts it.
  `runtime_metrics` returns the tags of your metrics as they are.
  Results are cut to a size and say so in `truncated` and `notes`. Collection runs at low priority, with a deadline, on this node or,
  when the call names them in `nodes`, on connected nodes over `:erpc`. A node that
  doesn't answer is reported in `errors` instead of failing the call.

  ## Options

  Pass options to `mount_runtime_tools/1`:

      mount_runtime_tools only: [:runtime_processes], max_rows: 500

  - `:max_rows` - rows returned at most. Default `100`.
  - `:max_bytes` - JSON size of the rows returned at most. Default `50_000`.
  - `:max_collect` - processes, tables, ports and sockets together, children,
    links of workers, or loaded applications looked at per node at most, and
    for `runtime_oban`, jobs counted per state. Default `100_000`.
  - `:timeout` - how long to wait for each node, in milliseconds, on top of
    any `window_ms`. Default `5_000`. For `runtime_eval`, how long the code
    may run. Default `30_000`.
  - `:max_window_ms` - the longest `window_ms` a call may ask for. Default
    `10_000`.
  - `:max_events` - trace events collected at most by `runtime_trace` and
    `runtime_call_latency`, errors kept at most by `runtime_errors` while it
    listens, telemetry events timed at most by `runtime_telemetry`, and
    measurements read at most by `runtime_metrics` from `:metrics_history` for
    each metric. Default `10_000`.
  - `:max_names` - routes, callbacks, tables, workers and hosts that
    `runtime_telemetry` tells apart at most per node. Default `1_000`.
  - `:endpoint` - for `runtime_eval`, the Phoenix endpoint whose code
    reloader recompiles changed code before the code runs. Default: the
    endpoint serving the request.
  - `:buffer` - for `runtime_errors`, the name of the
    `Phantom.Tools.Runtime.ErrorBuffer`. Default
    `Phantom.Tools.Runtime.ErrorBuffer`.
  - `:max_assigns` - how many LiveViews `runtime_phoenix` reads the state of,
    with `:sys.get_state` and half of `:timeout` to answer, to size their
    assigns. Default `3`. `0` never reads state.
  - `:mask_topic` - the function `runtime_phoenix` passes each PubSub topic
    through, to group topics and hide IDs and tokens in them. Default
    `mask_topic/1`. Give a remote capture, such as `&MyApp.MCP.mask_topic/1`,
    so it reaches other nodes.
  - `:oban` - for `runtime_oban`, the name of the Oban instance. Default
    `Oban`.
  - `:broadway_buffer` - for `runtime_broadway`, the name of the
    `Phantom.Tools.Runtime.BroadwayBuffer`, which has to run on each node for its
    pipelines' figures to be read. Default `Phantom.Tools.Runtime.BroadwayBuffer`.
  - `:env_keys` - for `runtime_system`, the names of the environment
    variables to return, such as `["PHX_HOST", "POOL_SIZE"]`. Default `[]`,
    none. Their values reach the model as they are, so never name a secret.
  - `:metrics` - for `runtime_metrics`, the module or `{module, function}`
    that returns your `Telemetry.Metrics` list, such as `MyAppWeb.Telemetry`,
    whose `metrics/0` is called. The same as LiveDashboard's `:metrics`.
    Default: none.
  - `:metrics_history` - for `runtime_metrics`, the
    `{module, function, args}` that returns a metric's past measurements, the
    same as LiveDashboard's `:metrics_history`. Default: none.
  - `:metrics_buffer` - for `runtime_metrics`, the name of the
    `Phantom.Tools.Runtime.MetricsBuffer`, which has to run on each node for its
    metrics to be read. It's read only when it keeps the same metrics as the
    ones here. Default `Phantom.Tools.Runtime.MetricsBuffer`.
  - `:repo` - for `runtime_db_stats`, the Ecto repo to ask, or a list of them.
    A call can name one of the list, and gets the first that runs if it names
    none. Default: any running repo.
  - `:sql_text` - whether `runtime_db_stats` returns the SQL of statements,
    with whatever values are in it, and of columns' defaults. Default `false`.

  ## Reading from code

  Each read-only tool has a function without the `runtime_` prefix, such as
  `memory/2` for `runtime_memory`, that reads the same without an MCP
  session, for a page of your own or a script. It takes the tool's arguments,
  with string keys, and the options above, and keeps the same caps and
  deadlines:

      {:ok, %{rows: rows, errors: errors}} =
        Phantom.Tools.Runtime.memory(%{"nodes" => ["all"]}, timeout: 2_000)

  It returns `{:error, message}`, such as when a process isn't running, or
  `{:ok, result}` with:

  - `:rows` - what was read, ready to encode as JSON: a pid or a module is
    text.
  - `:total` - how many rows there were before the caps.
  - `:truncated` - whether anything was left out.
  - `:notes` - what to know about the rows, such as what a cap left out.
  - `:errors` - the nodes that didn't answer, each with its `:node` and
    `:error`.

  > #### They don't authorize {: .warning}
  >
  > These functions skip `c:Phantom.Router.connect/2`, the session's allowed
  > tools, the check of arguments against the tool's schema, and the telemetry
  > an audit listens to. Check who's asking before you call them, and pass only
  > arguments of the types and names listed, since others can raise.

  They block until every node answers, for up to `:timeout` and any
  `window_ms`. Only `process/2` can take longer, since its lookup of a name on
  another node has no deadline. In a LiveView, call them from
  `Phoenix.LiveView.start_async/3`.
  """

  @compile {:no_warn_undefined, Phoenix.CodeReloader}

  alias Phantom.Tools.Dev.LogBuffer
  alias Phantom.Tools.Runtime.BroadwayBuffer
  alias Phantom.Tools.Runtime.BroadwayCollect
  alias Phantom.Tools.Runtime.Collect
  alias Phantom.Tools.Runtime.DbStatsCollect
  alias Phantom.Tools.Runtime.ErrorBuffer
  alias Phantom.Tools.Runtime.MetricsBuffer
  alias Phantom.Tools.Runtime.MetricsCollect
  alias Phantom.Tools.Runtime.ObanCollect
  alias Phantom.Tools.Runtime.OsCollect
  alias Phantom.Tools.Runtime.PhoenixCollect
  alias Phantom.Tools.Runtime.PortCollect
  alias Phantom.Tools.Runtime.TableCollect
  alias Phantom.Tools.Runtime.TelemetryCollect
  alias Phantom.Tools.Runtime.Trace

  @defaults [
    max_rows: 100,
    max_bytes: 50_000,
    max_collect: 100_000,
    timeout: 5_000,
    max_window_ms: 10_000,
    max_events: 10_000,
    max_names: 1_000,
    max_assigns: 3,
    env_keys: [],
    metrics: nil,
    metrics_history: nil,
    repo: nil,
    sql_text: false
  ]

  @eval_timeout 30_000

  # How long runtime_errors listens on a node without an ErrorBuffer.
  @listen_ms 1_000

  # How long runtime_telemetry listens when the call doesn't say.
  @telemetry_ms 5_000

  # How long runtime_os measures CPU use when the call doesn't say.
  @cpu_ms 1_000

  # How long runtime_port waits for the process that a socket belongs to.
  @owner_ms 1_000

  # How long a job runs before runtime_oban calls it stuck, in seconds.
  @stuck_after_s 600

  # What each can be sorted by from code. Its tool ranks by the numbers only.
  @table_columns %{
    "ets" => ~w[name node owner type size memory],
    "dets" => ~w[name node type size file_size],
    "mnesia" => ~w[name node type size memory],
    "all" => ~w[name kind node owner type size bytes]
  }
  @port_columns ~w[name node type state local_address peer_address queue_size input output]
  @error_columns ~w[why where node count last_at]

  ## Tools

  @doc "Memory by category, counts against their limits, allocators, I/O, run queues and uptime."
  def runtime_memory(args, session, opts \\ []), do: args |> memory(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_memory` returns: memory, counts against their limits,
  I/O and run queues, one row for each node.

  Arguments: `"allocators"`, `"window_ms"` and `"nodes"`.

      iex> {:ok, %{rows: [row], errors: []}} = Phantom.Tools.Runtime.memory()
      iex> row.node == to_string(node()) and row.memory.total > 0
      true
  """
  def memory(args \\ %{}, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    {window, notes} = window(args, opts)
    collect_opts = %{window_ms: window, allocators: args["allocators"] == true}

    args
    |> on_nodes(opts, :memory, [collect_opts], window)
    |> result(opts, notes)
  end

  @doc "OTP, Elixir, Phoenix and app versions, architecture, and every loaded application."
  def runtime_system(args, session, opts \\ []) do
    opts = Keyword.put_new(opts, :app, Application.get_application(session.router))
    args |> system(opts) |> reply(session)
  end

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_system` returns: versions, architecture and loaded
  applications, one row for each node.

  Arguments: `"nodes"`. Besides the module's options, `:app` names the
  application to show as `app`, with its version. The tool shows the one its
  router belongs to.

      iex> {:ok, %{rows: [row]}} = Phantom.Tools.Runtime.system(%{}, app: :phantom_mcp)
      iex> row.app == "phantom_mcp" and row.elixir_version == System.version()
      true
  """
  def system(args \\ %{}, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)

    collect_opts = %{
      app: opts[:app],
      env_keys: opts[:env_keys],
      max_collect: opts[:max_collect]
    }

    args
    |> on_nodes(opts, :system, [collect_opts], 0)
    |> fit_lists(
      [:applications],
      "Cut the applications to fit; application_count counts them all.",
      opts
    )
    |> result(opts, [])
  end

  @doc "The machine's CPU load and use, memory, swap and disks, from OTP's `os_mon`."
  def runtime_os(args, session, opts \\ []), do: args |> os(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_os` returns: the machine's CPU, memory, swap and disks,
  one row for each node that runs `os_mon`.

  Arguments: `"window_ms"`, 1,000 by default, and `"nodes"`.
  """
  def os(args \\ %{}, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    default_window = min(@cpu_ms, opts[:max_window_ms])
    {window, notes} = window(Map.put_new(args, "window_ms", default_window), opts)
    collect_opts = %{window_ms: window, timeout: opts[:timeout]}

    args
    |> on_nodes(opts, {OsCollect, :os}, [collect_opts], window)
    |> fit_lists(
      [:disks],
      "Cut the disks to fit, keeping the fullest; disk_count counts them all.",
      opts
    )
    |> result(opts, notes)
  end

  @doc "Processes ranked, filtered or grouped."
  def runtime_processes(args, session, opts \\ []), do: args |> processes(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_processes` returns: processes, ranked, filtered or grouped.

  Arguments: `"order_by"` (`"memory"`, `"total_heap_size"`, `"reductions"` or
  `"message_queue_len"`), `"group_by"` (`"initial_call"`, `"registered_name"`
  or `"application"`), `"name"`, `"registered_name"`, `"initial_call"`,
  `"application"`, `"live_view"`, `"limit"`, `"window_ms"` and `"nodes"`. From
  code only, also `"direction"`: `"desc"`, the default, or `"asc"`, which ranks the
  smallest first.

      iex> {:ok, result} = Phantom.Tools.Runtime.processes(%{"limit" => 1})
      iex> [%{pid: "#PID<" <> _}] = result.rows
      iex> result.truncated and result.total > 1
      true
  """
  def processes(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)
    order_by = order_by(args["order_by"] || "memory", window)
    direction = direction(args["direction"])

    collect_opts = %{
      name: args["name"],
      registered_name: args["registered_name"],
      initial_call: args["initial_call"],
      application: args["application"],
      live_view: args["live_view"],
      group_by: args["group_by"] && field(args["group_by"]),
      order_by: order_by,
      direction: direction,
      limit: limit(args, opts),
      window_ms: window,
      max_collect: opts[:max_collect]
    }

    args
    |> on_nodes(opts, :processes, [collect_opts], window)
    |> sort(order_by, direction)
    |> result(opts, notes)
  end

  @doc "One process, by pid or registered name."
  def runtime_process(args, session, opts \\ []), do: args |> process(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_process` returns: one process in detail, as the only row.

  Arguments: `"process"`, a pid such as `"<0.123.0>"` or a registered name,
  and `"node"`, where to look up a name. The `:timeout` option is the
  deadline for reading the process, and the lookup of a name on another node
  has none.

      iex> {:ok, %{rows: [row]}} = Phantom.Tools.Runtime.process(%{"process" => inspect(self())})
      iex> row.pid == inspect(self())
      true

      iex> Phantom.Tools.Runtime.process(%{"process" => "no_such_process"})
      {:error, "No process is registered as no_such_process."}
  """
  def process(%{"process" => ref} = args, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)

    with {:ok, pid} <- resolve_process(ref, args["node"]),
         {:ok, row} <- process_info(pid, opts[:timeout]) do
      result(%{rows: [row], total: 1, notes: [], errors: []}, opts, [])
    end
  end

  @doc "ETS, DETS or Mnesia tables with their size and memory, never their contents."
  def runtime_ets(args, session, opts \\ []), do: args |> ets(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_ets` returns: ETS tables with their size and memory, or the
  DETS or Mnesia tables.

  Arguments: `"kind"` (`"ets"`, the default, `"dets"`, `"mnesia"` or `"all"`), `"order_by"`
  (`"memory"` or `"size"`), `"name"`, `"limit"`, `"window_ms"` and `"nodes"`. From
  code only, `"order_by"` can also be `"name"`, `"node"`, `"owner"` or `"type"`, and
  `"direction"` `"desc"`, the default, or `"asc"`. By `"owner"`, each row has the
  `owner_name` it's sorted by.

  An ETS or DETS table that Mnesia keeps has its `mnesia_storage`, such as
  `ram_copies`.

  A DETS table has a `type`, a `size` in objects and a `file_size` in bytes, which
  `"memory"` ranks by. From code, `"order_by"` can also be `"name"`, `"node"`,
  `"type"` or `"file_size"`.

  A Mnesia table is listed on each node that has a copy of it, with its `type`, its
  `storage` there, `size` in objects, `memory` in bytes, and the nodes in `copies`. The
  `memory` of one with the storage `disc_only_copies` is the size of its file. From
  code, `"order_by"` can also be `"name"`, `"node"` or `"type"`. Where Mnesia doesn't run, a note
  says so. It's never started.

  Each DETS and Mnesia table has a tenth of `:timeout` to answer. One that doesn't
  has a row with the reason in `error`, as does one whose file fails during this read, but
  not in later reads. Those come first, whatever the order. `"window_ms"` only measures with
  the kind `"ets"`.

  With `"all"`, each row has its `kind` and its `bytes`: its memory, or the size of its
  file, which `"memory"` ranks by. A table that Mnesia keeps is listed once, as Mnesia's.
  From code, `"order_by"` can also be what it can for ETS, or `"kind"`.
  """
  def ets(args \\ %{}, opts \\ []) do
    kind = args["kind"] || "ets"
    opts = merge(opts, args)
    {window, notes} = table_window(kind, args, opts)

    with {:ok, columns} <- table_columns(kind),
         {:ok, column} <- column(table_order(kind, args["order_by"] || "memory"), columns) do
      order_by = order_by(column, window)
      direction = direction(args["direction"])

      collect_opts = %{
        name: args["name"],
        order_by: order_by,
        direction: direction,
        limit: limit(args, opts),
        window_ms: window,
        max_collect: opts[:max_collect],
        timeout: opts[:timeout]
      }

      args
      |> on_nodes(opts, table_collector(kind), [collect_opts], window)
      |> sort_tables(order_by, direction)
      |> result(opts, notes)
    end
  end

  defp table_columns(kind) do
    with :error <- Map.fetch(@table_columns, kind),
         do: {:error, "There's no kind of table #{inspect(kind)}, only ets, dets, mnesia, all."}
  end

  defp table_window("ets", args, opts), do: window(args, opts)

  defp table_window(_kind, args, opts) do
    case window(args, opts) do
      {0, notes} -> {0, notes}
      {_window, _notes} -> {0, ["window_ms only measures with kind ets."]}
    end
  end

  defp table_order("dets", "memory"), do: "file_size"
  defp table_order("all", "memory"), do: "bytes"
  defp table_order(_kind, column), do: column

  defp table_collector("ets"), do: :ets
  defp table_collector("dets"), do: {TableCollect, :dets}
  defp table_collector("mnesia"), do: {TableCollect, :mnesia}
  defp table_collector("all"), do: {TableCollect, :all}

  defp sort_tables(result, field, direction),
    do: %{result | rows: TableCollect.sort(result.rows, field, direction)}

  @doc group: "Reading from code"
  @doc """
  Reads one ETS table: what `ets/2` has of it, and the processes that have it fixed, as
  `fixed_by`. Never its contents.

  Arguments: `"table"`, the `name` of a named table or the `id` of another, as `ets/2`
  has them, and `"nodes"`, where to look for it. A named one is a row for each node
  that has it.

      iex> {:ok, %{rows: [row]}} = Phantom.Tools.Runtime.ets_table(%{"table" => ":ac_tab"})
      iex> row.named_table
      true

      iex> Phantom.Tools.Runtime.ets_table(%{"table" => ":no_such_table"})
      {:error, "There's no ETS table :no_such_table."}
  """
  def ets_table(%{"table" => ref} = args, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)

    case on_nodes(args, opts, :ets_table, [ref], 0) do
      %{rows: [], errors: []} -> {:error, "There's no ETS table #{ref}."}
      result -> result(result, opts, [])
    end
  end

  @doc "Ports and sockets with their owner, addresses, state, type and bytes in and out."
  def runtime_ports(args, session, opts \\ []), do: args |> ports(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_ports` returns: ports and sockets.

  Arguments: `"order_by"` (`"queue_size"`, `"input"` or `"output"`),
  `"name"`, `"limit"`, `"window_ms"` and `"nodes"`. From code only, `"order_by"`
  can also be `"name"`, `"node"`, `"type"`, `"state"`, `"local_address"` or
  `"peer_address"`, and `"direction"` `"desc"`, the default, or `"asc"`. Those
  without a value are last in both.

  With `"window_ms"`, each row also has `input_delta` and `output_delta`, the
  bytes in and out during the window, and `input_per_s` and `output_per_s`, which
  `"input"` and `"output"` then sort by. What opens or closes during the window
  is left out.

  Erlang doesn't count the bytes of a file sent with `:file.sendfile/2` from a
  socket of the default `inet` backend, so they're in none of these.
  """
  def ports(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)

    with {:ok, column} <- column(args["order_by"] || "queue_size", @port_columns) do
      order_by = port_order(column, window)
      direction = direction(args["direction"])

      collect_opts = %{
        name: args["name"],
        order_by: order_by,
        direction: direction,
        limit: limit(args, opts),
        window_ms: window,
        max_collect: opts[:max_collect]
      }

      args
      |> on_nodes(opts, :ports, [collect_opts], window)
      |> sort(order_by, direction)
      |> result(opts, notes)
    end
  end

  defp port_order("input", window) when window > 0, do: :input_per_s
  defp port_order("output", window) when window > 0, do: :output_per_s
  defp port_order(column, _window), do: field(column)

  @doc "One port or socket, by its ID or registered name."
  def runtime_port(args, session, opts \\ []), do: args |> port(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_port` returns: one port or socket in detail.

  Arguments: `"port"`, what `ports/2` has as `port`, `socket` or
  `registered_name`, and `"nodes"`, where to look for it. A port means something
  only on its own node, so one with a registered name is a row for each node
  that has it, and an ID that another node's row has needs that row's node.

  Some of its details come from a process, which can be stuck: the options of
  a socket of the `socket` backend, and what's known of a TLS connection. After
  a second, or half of `:timeout` when that's less, the row has `nil` for them
  and their names in `unanswered`.

      iex> {:ok, %{rows: [row]}} = Phantom.Tools.Runtime.port(%{"port" => "#Port<0.0>"})
      iex> row.name
      "forker"

      iex> Phantom.Tools.Runtime.port(%{"port" => "no_such_port"})
      {:error, "No port or socket no_such_port is open."}
  """
  def port(%{"port" => ref} = args, opts \\ []) do
    local_ref = String.replace(ref, ~r/^#(Port|Socket)<\d+\./, "#\\1<0.")

    if local_ref != ref and args["nodes"] in [nil, []],
      do: {:error, "#{ref} is the ID of a port on another node. Pass its node in nodes."},
      else: read_port(local_ref, args, Keyword.merge(@defaults, opts))
  end

  # A node's number for another node means something only to itself, so an ID
  # that has one can't say which node it's of.
  defp read_port(local_ref, %{"port" => ref} = args, opts) do
    owner_timeout = min(@owner_ms, div(opts[:timeout], 2))

    args
    |> on_nodes(opts, {PortCollect, :port}, [local_ref, %{owner_timeout: owner_timeout}], 0)
    |> fit_lists(
      [:links, :monitors, :monitored_by],
      "Cut the links and monitors to fit.",
      opts
    )
    |> found_port(ref, opts)
  end

  defp found_port(%{rows: [], errors: []}, ref, _opts),
    do: {:error, "No port or socket #{ref} is open."}

  defp found_port(result, _ref, opts), do: result(result, opts, [])

  @doc "The applications' supervision trees, with the processes linked to their workers."
  def runtime_supervisors(args, session, opts \\ []),
    do: args |> supervisors(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_supervisors` returns: the supervision trees, a row for each child.

  Arguments: `"application"`, `"max_depth"`, `"limit"` and `"nodes"`.

      iex> {:ok, %{rows: rows}} = Phantom.Tools.Runtime.supervisors(%{"application" => "phantom_mcp"})
      iex> rows != [] and Enum.all?(rows, &(&1.application == "phantom_mcp"))
      true
  """
  def supervisors(args \\ %{}, opts \\ []) do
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
    |> result(opts, [])
  end

  @doc "DBConnection pools, such as Postgrex's: who holds each connection and who waits."
  def runtime_db_pool(args, session, opts \\ []), do: args |> db_pool(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_db_pool` returns: DBConnection pools, their holders and waiters.

  Arguments: `"limit"`, `"window_ms"` and `"nodes"`.
  """
  def db_pool(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)

    collect_opts = %{
      limit: opts[:max_rows],
      max_collect: opts[:max_collect],
      window_ms: window,
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, :db_pools, [collect_opts], window)
    |> sort(:waiting)
    |> fit_lists(
      [:waiters, :holders],
      "Cut the holders and waiters of the busiest pools to fit; in_use and waiting count them all.",
      opts
    )
    |> result(opts, notes)
  end

  @doc "One of the database's statistics, such as index use, table sizes, cache hits or locks."
  def runtime_db_stats(args, session, opts \\ []), do: args |> db_stats(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_db_stats` returns: one of the database's own statistics.

  Arguments: `"show"`, the statistic, `"name"`, `"repo"`, `"limit"` and
  `"nodes"`.
  """
  def db_stats(%{"show" => show} = args, opts \\ []) do
    opts = merge(opts, args)

    collect_opts = %{
      show: show,
      name: args["name"],
      repo: args["repo"],
      repos: repos(opts),
      sql_text: opts[:sql_text] == true,
      limit: limit(args, opts),
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, {DbStatsCollect, :stats}, [collect_opts], 0)
    |> result(opts, [])
  end

  @doc group: "Reading from code"
  @doc """
  Reads which Ecto repos `db_stats/2` can ask: a row for each node, with the
  names of its `:repos`. They're those in the `:repo` option that run there, in
  its order, or without it every one that runs, by name. It asks no database.

  Arguments: `"nodes"`.
  """
  def db_repos(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)

    args
    |> on_nodes(opts, {DbStatsCollect, :repos}, [repos(opts)], 0)
    |> result(opts, [])
  end

  defp repos(opts), do: opts[:repo] && List.wrap(opts[:repo])

  @doc "A short trace on this node: who sends to a process, calls per function or how long they take, or a process's exits."
  def runtime_trace(args, session, opts \\ []),
    do: args |> trace(Keyword.delete(opts, :calls)) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Runs the trace that `runtime_trace` runs, on this node.

  Arguments: `"mode"` (`"messages_to"`, `"calls"`, `"durations"` or `"exits"`),
  `"process"`, `"module"` and `"window_ms"`, 1,000 by default. It returns an
  error when a trace is already running on the node, or when a module gets too
  many calls for `"durations"`. Start one only when someone asks for it, never
  on a refresh.

  With the option `calls: true`, the result of `"durations"` also has `:calls`,
  every call in order, which no cap but `:max_events` cuts. Each has its `:id`,
  the id of its `:caller` if that's a function of the module too, its
  `:process`, `:function` and `:started_ns`, since the trace began, and its
  `:time_ns`, which is `nil` for one in `:unfinished`. Both are in nanoseconds,
  so that the times of many short calls add up.
  """
  def trace(%{"mode" => mode} = args, opts \\ []) do
    opts = Keyword.merge(@defaults, opts)
    {window, notes} = window(Map.put_new(args, "window_ms", 1_000), opts)

    with {:ok, target} <- trace_target(mode, args),
         {:ok, %{rows: rows, capped: capped} = traced} <-
           Trace.run(mode, target, window, opts[:max_events]) do
      notes = if capped, do: ["Stopped after #{opts[:max_events]} events." | notes], else: notes
      result = %{rows: rows, total: length(rows), notes: notes, errors: [], truncated: capped}
      {:ok, result} = result(result, opts, [])
      {:ok, if(opts[:calls], do: Map.merge(result, Map.take(traced, [:calls])), else: result)}
    end
  end

  @doc "One GenServer's messages over a short window: mailbox wait and handling time, callers, busy time."
  def runtime_call_latency(args, session, opts \\ []),
    do: args |> call_latency(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Runs the trace that `runtime_call_latency` runs: one GenServer on this node.

  Arguments: `"process"`, `"window_ms"`, 1,000 by default, and `"limit"`. It
  shares `trace/2`'s one trace at a time.
  """
  def call_latency(%{"process" => ref} = args, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(Map.put_new(args, "window_ms", 1_000), opts)

    with {:ok, pid} <- trace_target("call_latency", args),
         {:ok, module} <- gen_server_module(pid, ref),
         target = %{pid: pid, module: module, limit: opts[:max_rows]},
         {:ok, result} <- Trace.run("call_latency", target, window, opts[:max_events]) do
      notes =
        if result.capped, do: ["Stopped after #{opts[:max_events]} events." | notes], else: notes

      result =
        Map.merge(result, %{errors: [], truncated: result.capped})

      result(result, opts, notes)
    end
  end

  @doc "Errors logged, grouped by who failed and why, with the latest crash's stacktrace."
  def runtime_errors(args, session, opts \\ []), do: args |> errors(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_errors` returns: errors logged, grouped by who failed and why.

  Arguments: `"window_ms"`, `"order_by"` (`"last_at"` or `"count"`),
  `"limit"` and `"nodes"`. From code only, `"order_by"` can also be `"why"`,
  `"where"` or `"node"`, and `"direction"` `"desc"`, the default, or `"asc"`.
  Without a `Phantom.Tools.Runtime.ErrorBuffer`, it listens for `"window_ms"`,
  1,000 by default.
  """
  def errors(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = if args["window_ms"], do: window(args, opts), else: {nil, []}

    with {:ok, column} <- column(args["order_by"] || "last_at", @error_columns) do
      order_by = field(column)
      direction = direction(args["direction"])

      collect_opts = %{
        buffer: Keyword.get(opts, :buffer, ErrorBuffer),
        window_ms: window,
        default_window_ms: min(@listen_ms, opts[:max_window_ms]),
        max_events: opts[:max_events],
        order_by: order_by,
        direction: direction,
        limit: limit(args, opts)
      }

      args
      |> on_nodes(opts, :errors, [collect_opts], window || collect_opts.default_window_ms)
      |> sort(order_by, direction)
      |> result(opts, notes)
    end
  end

  @doc "A Phoenix application's endpoints, unreachable routes, LiveViews, channels or PubSub topics."
  def runtime_phoenix(args, session, opts \\ []), do: args |> phoenix(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_phoenix` returns: one view of a Phoenix application.

  Arguments: `"show"` (`"endpoints"`, `"unreachable_routes"`,
  `"live_views"`, `"channels"` or `"pubsub"`), `"name"`, `"limit"`,
  `"window_ms"` and `"nodes"`.
  """
  def phoenix(%{"show" => show} = args, opts \\ []) do
    opts = merge(opts, args)
    {window, notes} = window(args, opts)

    collect_opts = %{
      name: args["name"],
      limit: limit(args, opts),
      window_ms: window,
      max_collect: opts[:max_collect],
      max_assigns: opts[:max_assigns],
      mask_topic: Keyword.get(opts, :mask_topic, &PhoenixCollect.mask_topic/1),
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, {PhoenixCollect, phoenix_collector(show)}, [collect_opts], window)
    |> sort(phoenix_order(show, window))
    |> result(opts, notes)
  end

  @doc "How long requests, LiveView callbacks, channel messages, queries, jobs and HTTP calls took over a window."
  def runtime_telemetry(args, session, opts \\ []), do: args |> telemetry(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_telemetry` returns: the timings of what finishes over a window.

  Arguments: `"show"` (`"requests"`, `"live_view"`, `"channels"`, `"ecto"`,
  `"oban"` or `"http"`), `"window_ms"`, 5,000 by default, `"limit"` and
  `"nodes"`.
  """
  def telemetry(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)
    default_window = min(@telemetry_ms, opts[:max_window_ms])
    {window, notes} = window(Map.put_new(args, "window_ms", default_window), opts)

    collect_opts = %{
      show: args["show"],
      window_ms: window,
      max_events: opts[:max_events],
      max_names: opts[:max_names],
      limit: limit(args, opts)
    }

    args
    |> on_nodes(opts, {TelemetryCollect, :telemetry}, [collect_opts], window)
    |> sort(:p95_us)
    |> result(opts, notes)
  end

  @doc "The application's own `Telemetry.Metrics`, over the last 10 minutes, with their history."
  def runtime_metrics(args, session, opts \\ []), do: args |> metrics(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_metrics` returns: your `Telemetry.Metrics` over the last
  10 minutes.

  Arguments: `"name"`, `"limit"` and `"nodes"`. Name your metrics in the
  `:metrics` option.

  It reads each node's `Phantom.Tools.Runtime.MetricsBuffer`, when that keeps the
  same metrics. A node without one has only the rows of `:metrics_history`, and a
  note says so.
  """
  def metrics(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)

    collect_opts = %{
      metrics: metrics_function(opts[:metrics]),
      metrics_history: opts[:metrics_history],
      metrics_buffer: Keyword.get(opts, :metrics_buffer, MetricsBuffer),
      name: args["name"],
      max_events: opts[:max_events],
      limit: limit(args, opts),
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, {MetricsCollect, :metrics}, [collect_opts], 0)
    |> by_rank()
    |> result(opts, [])
  end

  @doc "Oban's queues with their backlog and producers, or its stuck, retrying, discarded, scheduled or unique jobs."
  def runtime_oban(args, session, opts \\ []), do: args |> oban(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_oban` returns: one view of Oban's queues or jobs.

  Arguments: `"show"` (`"queues"`, `"stuck"`, `"retrying"`, `"discarded"`,
  `"scheduled"` or `"unique"`), `"queue"`, `"worker"`, `"older_than_s"`,
  `"limit"` and `"nodes"`.
  """
  def oban(%{"show" => show} = args, opts \\ []) do
    opts = merge(opts, args)

    collect_opts = %{
      oban: Keyword.get(opts, :oban, Oban),
      queue: args["queue"],
      worker: args["worker"],
      older_than_s: args["older_than_s"] || @stuck_after_s,
      limit: limit(args, opts),
      max_collect: opts[:max_collect],
      timeout: opts[:timeout]
    }

    args
    |> on_nodes(opts, {ObanCollect, oban_collector(show)}, [collect_opts], 0)
    |> uniq_jobs()
    |> result(opts, [])
  end

  @doc "Broadway's pipelines, with each stage's processes, options, throughput, failures and times."
  def runtime_broadway(args, session, opts \\ []), do: args |> broadway(opts) |> reply(session)

  @doc group: "Reading from code"
  @doc """
  Reads what `runtime_broadway` returns: the Broadway pipelines, those that fail most
  first, each with its `stages` in the order messages go through them.

  Arguments: `"pipeline"`, `"limit"` and `"nodes"`.

  A stage's `messages`, `failed`, times and `busy` are over the last 10 minutes, from
  each node's `Phantom.Tools.Runtime.BroadwayBuffer`. Without one they're nil, and a
  note says so. They're always nil for producers, which Broadway has no events for.
  """
  def broadway(args \\ %{}, opts \\ []) do
    opts = merge(opts, args)

    collect_opts = %{
      buffer: Keyword.get(opts, :broadway_buffer, BroadwayBuffer),
      pipeline: args["pipeline"],
      limit: limit(args, opts),
      timeout: opts[:timeout]
    }

    result = on_nodes(args, opts, {BroadwayCollect, :pipelines}, [collect_opts], 0)
    result(%{result | rows: BroadwayCollect.rank(result.rows)}, opts, [])
  end

  @doc """
  Masks the IDs and tokens in a PubSub topic, as `runtime_phoenix` shows it.

  Splits the topic on `:` and keeps a part only when it looks like a name:
  lowercase letters, `_`, `-` or `.`, starting with a letter, at most 32
  long, and not a LiveView id (`phx-...`). Every other part, such as an ID, a
  UUID, a token or an email address, shows as `*`.

      iex> Phantom.Tools.Runtime.mask_topic("room:123")
      "room:*"

      iex> Phantom.Tools.Runtime.mask_topic("room:lobby")
      "room:lobby"

  Pass your own function as `:mask_topic` to show more or less.
  """
  defdelegate mask_topic(topic), to: PhoenixCollect

  @doc """
  Evaluates Elixir code on this node and returns the result and its output.
  When the endpoint has a code reloader, changed code is recompiled first.
  """
  def runtime_eval(%{"code" => code}, session, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @eval_timeout)

    case reload(opts[:endpoint] || session.endpoint) do
      :ok ->
        {:reply, evaluate(code, timeout), session}

      {:error, output} ->
        {:reply, Phantom.Tool.error("The code didn't compile, so nothing ran.\n\n" <> output),
         session}
    end
  end

  ## Declarations

  # What every collecting tool returns.
  @rows_schema %{
    type: "object",
    required: [:rows, :truncated, :notes, :errors],
    properties: %{
      rows: %{type: "array", items: %{type: "object"}},
      truncated: %{type: "boolean"},
      notes: %{type: "array", items: %{type: "string"}},
      errors: %{
        type: "array",
        items: %{
          type: "object",
          required: [:node, :error],
          properties: %{node: %{type: "string"}, error: %{type: "string"}}
        }
      }
    }
  }

  @doc false
  # The tool declarations that `Phantom.Router.mount_runtime_tools/1` expands.
  def __tools__ do
    rows_schema = Macro.escape(@rows_schema)

    nodes =
      quote do
        field :nodes, {:array, :string},
          description:
            ~s|Node names to look at, or ["all"] for every connected node. Default this node.|
      end

    window =
      quote do
        field :window_ms, :integer,
          minimum: 0,
          description: "Sample twice this many milliseconds apart and report the changes."
      end

    limit =
      quote do
        field :limit, :integer, minimum: 1, description: "Rows to return at most."
      end

    [
      runtime_memory:
        quote do
          tool :runtime_memory,
            description: """
            Memory of the running application by category (processes, binary, ETS, \
            code, atoms...), process, port, atom and ETS counts against their limits, \
            memory taken from the OS by the allocators against what is in use, \
            bytes of I/O through ports since the node started, the run queue split \
            into CPU and I/O, and uptime. With window_ms, also the change over that \
            window. With allocators, the same memory by allocator, which shows where \
            it is fragmented.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :allocators, :boolean,
              description: """
              Also split the allocated memory by allocator, each with its maximum \
              since the node started. Default false.\
              """

            unquote(nodes)
            unquote(window)
          end
        end,
      runtime_system:
        quote do
          tool :runtime_system,
            description: """
            What the application runs on: OTP, ERTS, Elixir, Phoenix and app \
            versions, the system architecture, and every loaded application with its \
            version, description and whether it's started. In env, only the \
            environment variables the mounting application named, null when unset.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            unquote(nodes)
          end
        end,
      runtime_os:
        quote do
          tool :runtime_os,
            description: """
            The machine under the application: CPU load averages, count and use in \
            percent of all CPUs, measured over window_ms; memory and swap in bytes; \
            and mounted disks, fullest first, as of os_mon's last check, up to 30 \
            minutes ago by default. In a container, CPU, memory and swap \
            are usually the host's, not the container's limits. Needs Erlang's os_mon \
            running, and says how to add it when it isn't. Null is what the OS \
            doesn't report. For the memory of the VM itself, use runtime_memory.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :window_ms, :integer,
              minimum: 100,
              description: "How long to measure CPU use, in milliseconds. Default 1000."

            unquote(nodes)
          end
        end,
      runtime_processes:
        quote do
          tool :runtime_processes,
            description: """
            Processes ranked by memory, heap size, reductions or message queue length, \
            optionally filtered by name, label, initial call or application, or \
            grouped by one of those with counts and sums. With live_view, only one \
            LiveView's processes. With window_ms, ranks by the change over that \
            window (*_delta fields), which finds what is busy or growing now. Each \
            has its process label, such as {:import_job, 42}.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :order_by, :string,
              enum: ~w[memory total_heap_size reductions message_queue_len],
              description:
                "What to rank by. Default memory, in bytes. total_heap_size is in words."

            field :group_by, :string,
              enum: ~w[initial_call registered_name application],
              description: "Group processes by this field, with counts and sums."

            field :name, :string,
              description:
                "Only processes whose label, registered name or initial call contains this, " <>
                  "in uppercase or lowercase."

            field :registered_name, :string,
              description: "Only processes whose registered name contains this."

            field :initial_call, :string,
              description:
                "Only processes whose initial call contains this, such as MyApp.Worker."

            field :application, :string, description: "Only processes of this application."

            field :live_view, :string,
              description: "Only processes that run this LiveView, such as MyAppWeb.OrderLive."

            unquote(limit)
            unquote(window)
            unquote(nodes)
          end
        end,
      runtime_process:
        quote do
          tool :runtime_process,
            description: """
            One process in detail: registered name, label, initial call, current function \
            and stacktrace (without arguments), status, links, monitors, ancestors, \
            supervisor, group leader, memory, stack size, garbage collection, \
            message queue length, error handler and the processes it suspends. \
            Never its state.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :process, :string,
              required: true,
              description: "A pid such as <0.123.0>, or a registered name such as MyApp.Worker."

            field :node, :string,
              description: "The node to look up a registered name on. Default this node."
          end
        end,
      runtime_ets:
        quote do
          tool :runtime_ets,
            description: """
            ETS tables with their name, owner, type, protection, size and memory, \
            ranked by memory or size. Never their contents. With window_ms, also \
            size and memory changes over that window, which finds growing tables. \
            With kind dets, the open DETS tables with their type, size and file \
            size. With kind mnesia, the Mnesia tables with their storage, size, \
            memory and the nodes that have a copy. With kind all, all of them, each \
            with its kind, and its bytes in memory or else on disk.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :kind, :string,
              enum: ~w[ets dets mnesia all],
              description: "Which tables to list. Default ets."

            field :order_by, :string,
              enum: ~w[memory size],
              description: "What to rank by. Default memory, which for dets is the file size."

            field :name, :string, description: "Only tables whose name contains this."
            unquote(limit)
            unquote(window)
            unquote(nodes)
          end
        end,
      runtime_ports:
        quote do
          tool :runtime_ports,
            description: """
            Ports, and sockets of both the inet and socket backends, with their \
            owner process, local and peer address, state, type, module, queue size \
            (ports only) and total bytes in and out. With window_ms, also the bytes \
            in and out during that window (*_delta) and per second (*_per_s), which \
            finds the connections with the most traffic now. Files sent with \
            sendfile, such as static files over HTTP, aren't counted for the inet \
            backend (name tcp_inet).\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :order_by, :string,
              enum: ~w[queue_size input output],
              description: """
              What to rank by. Default queue_size. With window_ms, input and output \
              rank by bytes per second.\
              """

            field :name, :string,
              description: """
              Only ports whose driver name, or sockets whose module name, contains \
              this, such as tcp.\
              """

            unquote(limit)
            unquote(window)
            unquote(nodes)
          end
        end,
      runtime_port:
        quote do
          tool :runtime_port,
            description: """
            One port or socket in detail: owner, addresses, state, type, traffic in \
            bytes and packets with the largest and average, bytes pending, socket \
            options (buffers, active, nodelay, keepalive, packet), memory, OS pid, \
            links and monitors; for a TLS connection, its protocol, cipher and the \
            subject of the peer's certificate. In unanswered, what a stuck process \
            didn't answer in time. Never what is sent or received.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :port, :string,
              required: true,
              description: """
              The port, socket or registered_name of a row of runtime_ports, such as \
              #Port<0.5>. Pass the row's node in nodes too.\
              """

            unquote(nodes)
          end
        end,
      runtime_supervisors:
        quote do
          tool :runtime_supervisors,
            description: """
            The running applications' supervision trees: each supervisor's children \
            with their id, pid, process label, type, status and depth. Under a \
            worker, the processes linked to it that no supervisor started, with type \
            linked and the worker's pid in linked_to.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :application, :string, description: "Only this application, such as my_app."
            field :max_depth, :integer, minimum: 0, description: "How deep to walk. Default 10."
            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_db_pool:
        quote do
          tool :runtime_db_pool,
            description: """
            Database connection pools of DBConnection, which Postgrex and Ecto use: \
            each pool's connection module and its connections counted as idle, in \
            use and unconnected (connecting, waiting to retry, or for a moment \
            while pinged after idling); the processes \
            holding a connection, with their \
            stacktrace; and the callers waiting for one, longest first, with how \
            long each has waited and its stacktrace. With window_ms, which holders \
            kept the same checkout through the window. Never the connections' state.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :limit, :integer,
              minimum: 1,
              description: "Pools, and holders and waiters per pool, to return at most."

            field :window_ms, :integer,
              minimum: 0,
              description: """
              Sample twice this many milliseconds apart. A holder that kept the same \
              checkout throughout gets held_ms_at_least, and is listed first.\
              """

            unquote(nodes)
          end
        end,
      runtime_db_stats:
        quote do
          tool :runtime_db_stats,
            description: """
            Statistics the database keeps, one at a time, from the application's \
            ecto_psql_extras, ecto_mysql_extras or ecto_sqlite3_extras. A note says \
            which to add when it's missing, and which statistics the database has \
            when it lacks the one asked for. On PostgreSQL, start with diagnose, a \
            health report; then cache_hit, unused_indexes, missing_fk_indexes, \
            seq_scans, bloat, total_table_size, blocking or long_running_queries. \
            Statements' SQL is left out unless the mounting application shows it. \
            Each call takes one connection of the application's pool for a short \
            while. Nodes that share a database return the same rows. For the pool \
            itself, use runtime_db_pool.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :show, :string,
              required: true,
              enum: unquote(DbStatsCollect.names()),
              description: "The statistic to show."

            field :name, :string,
              description: "Only rows with a value that contains this, such as a table's name."

            field :repo, :string,
              description: "The Ecto repo to ask, such as MyApp.Repo, when several run."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_trace:
        quote do
          tool :runtime_trace,
            description: """
            A short trace on this node, one at a time. Mode messages_to counts who \
            sends messages to a process and what kind (never their contents). Mode \
            calls counts calls and time per function of a module. Mode durations \
            times each call to a module's functions (calls, p50, p95, max), and refuses \
            a module that is too busy to time. Mode exits reports what a process \
            starts, links to and how it exits.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :mode, :string,
              required: true,
              enum: ~w[messages_to calls durations exits],
              description: "What to trace."

            field :process, :string,
              description: """
              A pid or registered name. For messages_to and exits, and for durations to \
              time the calls of one process alone.\
              """

            field :module, :string,
              description: "For calls and durations: the module, such as MyApp.Repo."

            field :window_ms, :integer,
              minimum: 1,
              description: "How long to trace, in milliseconds. Default 1000."
          end
        end,
      runtime_call_latency:
        quote do
          tool :runtime_call_latency,
            description: """
            Traces one GenServer on this node for a short window and times each \
            message it handles: how long it waited in the mailbox and how long its \
            callback ran (p50, p95, max). Rows by section: summary (how busy the \
            process was), calls by request, messages (casts and others) by kind, \
            and callers by the time they were blocked. Never the state or message \
            contents. One trace at a time per node, shared with runtime_trace.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :process, :string,
              required: true,
              description: "A pid such as <0.123.0>, or a registered name such as MyApp.Cache."

            field :window_ms, :integer,
              minimum: 1,
              description: "How long to trace, in milliseconds. Default 1000."

            field :limit, :integer,
              minimum: 1,
              description: "Rows at most, the summary among them, shared between the sections."
          end
        end,
      runtime_errors:
        quote do
          tool :runtime_errors,
            description: """
            Errors the application logged, grouped by who failed (registered name, \
            process label or initial call) and why (the exception module or exit \
            class), each with its count, first and last time, where it failed or was \
            logged and the latest crash's stacktrace. Never an exception's message, a \
            logged message, or a crash report's state or last message. Reads the \
            errors kept by Phantom.Tools.Runtime.ErrorBuffer, or \
            without one, listens for window_ms.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :window_ms, :integer,
              minimum: 0,
              description: """
              How long to wait for new errors, in milliseconds. Default 0 with an \
              ErrorBuffer, else 1000.\
              """

            field :order_by, :string,
              enum: ~w[last_at count],
              description:
                "What to rank by: the latest first, or the most often. Default last_at."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_phoenix:
        quote do
          tool :runtime_phoenix,
            description: """
            A Phoenix application, one view at a time. Show endpoints for each \
            endpoint's URL, listeners, origin check, PubSub server and sockets (never \
            its secrets). Show unreachable_routes for routes an earlier route always \
            matches first. Show live_views for LiveView processes by view with their \
            memory, and for the largest of the biggest views, which assigns hold it \
            (names and sizes, never values); with window_ms, memory growth. Show \
            channels for channel processes by module, and pubsub for subscribers by \
            topic, with IDs and tokens in topics masked as *, such as room:*.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :show, :string,
              required: true,
              enum: ~w[endpoints unreachable_routes live_views channels pubsub],
              description: "What to show."

            field :name, :string,
              description:
                "Only endpoints, routers, views, channel modules or masked topics whose name contains this."

            unquote(limit)
            unquote(window)
            unquote(nodes)
          end
        end,
      runtime_telemetry:
        quote do
          tool :runtime_telemetry,
            description: """
            Listens to the application's telemetry for a short window and times what \
            finished in it, slowest p95 first: Phoenix requests by route, LiveView \
            callbacks, channel messages, Ecto queries by table with the wait for a \
            pool connection (queue_*), Oban jobs with their time in the queue, and \
            Finch and Req calls by host. Each row has its count, errors, p50, \
            p95 and max. Never params, SQL, job arguments or paths. IDs and tokens in \
            client event names are masked as *. One at a time per node.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :show, :string,
              enum: ~w[requests live_view channels ecto oban http],
              description: "Listen to this section only. Default all of them."

            field :window_ms, :integer,
              minimum: 1,
              description: "How long to listen, in milliseconds. Default 5000."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_metrics:
        quote do
          tool :runtime_metrics,
            description: """
            The metrics the application defines for itself with Telemetry.Metrics, \
            the ones LiveDashboard charts, summarized by their tags: a counter's \
            count, a sum, a last value, or a summary's or distribution's min, avg, \
            p50, p95 and max, in the metric's unit. Reads the last 10 minutes from \
            each node's Phantom.Tools.Runtime.MetricsBuffer, as rows with source \
            buffer. A note names a node without one. When the application keeps a \
            history, also rows with source history, by label, with first_at and \
            last_at. A note names the metrics without events.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :name, :string,
              description: "Only metrics whose name contains this, such as repo.query."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_oban:
        quote do
          tool :runtime_oban,
            description: """
            Oban's queues and jobs, one view at a time, to find why jobs are stuck, \
            retrying, discarded or backed up. Show queues for each queue's jobs by \
            state, how long its oldest available job has waited, and its producers \
            (paused, limit, running). With Oban Met, also how many finish and fail per \
            minute, and their p95 run and wait times. Show stuck for jobs executing longer than \
            older_than_s, and whether a producer still runs them (holder). Show \
            retrying, discarded or scheduled for those jobs, with the exceptions they \
            failed with. Show unique for the unfinished jobs a worker's new unique \
            jobs can conflict with. Never a job's args, meta or error messages.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :show, :string,
              required: true,
              enum: ~w[queues stuck retrying discarded scheduled unique],
              description: "What to show. Start with queues."

            field :queue, :string, description: "Only this queue, such as default."

            field :worker, :string,
              description: "Only this worker's jobs, such as MyApp.Worker. Not for queues."

            field :older_than_s, :integer,
              minimum: 0,
              description: "For stuck: seconds a job has been executing at least. Default 600."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_broadway:
        quote do
          tool :runtime_broadway,
            description: """
            Broadway's pipelines, those that fail most first, to find the stage that \
            fails messages, is slow or holds the others up. Each has its stages in the \
            order messages go through them (producers, processors, and each batcher with \
            its batch processors), with their options, how many processes run of the \
            concurrency set, and the messages waiting in their mailboxes. With \
            Phantom.Tools.Runtime.BroadwayBuffer running, also over the last 10 minutes: \
            messages and failures, p50 and p95 for one message or, for batch processors, \
            one batch, and busy, the share of their time the processes worked, from 0 to \
            1. Never a message, its data or its metadata.\
            """,
            read_only: true,
            output_schema: unquote(rows_schema) do
            field :pipeline, :string,
              description: "Only pipelines whose name contains this, such as MyApp.Orders."

            unquote(limit)
            unquote(nodes)
          end
        end,
      runtime_eval:
        quote do
          tool :runtime_eval,
            description: """
            Evaluates Elixir code on this node and returns the inspected result and \
            anything it printed. It can change the running system. Prefer the other \
            runtime tools to look around.\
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
            ~w[memory total_heap_size reductions message_queue_len size queue_size input output
               initial_call registered_name application last_at count name node owner type
               state local_address peer_address why where file_size kind bytes]a,
            &{to_string(&1), &1}
          )

  # Argument values are checked against the schema's enum before they get here.
  defp field(name), do: Map.fetch!(@fields, name)

  defp column(name, columns) do
    if name in columns,
      do: {:ok, name},
      else: {:error, "Can't sort by #{inspect(name)}, only by #{Enum.join(columns, ", ")}."}
  end

  defp order_by(name, 0), do: field(name)
  defp order_by(name, _window), do: Collect.delta_key(field(name))

  defp direction("asc"), do: :asc
  defp direction(_desc), do: :desc

  @phoenix_collectors Map.new(
                        ~w[endpoints unreachable_routes live_views channels pubsub]a,
                        &{to_string(&1), &1}
                      )

  defp phoenix_collector(show), do: Map.fetch!(@phoenix_collectors, show)

  @oban_collectors Map.new(
                     ~w[queues stuck retrying discarded scheduled unique]a,
                     &{to_string(&1), &1}
                   )

  defp oban_collector(show), do: Map.fetch!(@oban_collectors, show)

  # Nodes that share a database each return its jobs. One job's rows differ
  # only in who holds it, which the node that took it knows best.
  defp uniq_jobs(result) do
    best = result.rows |> Enum.group_by(&job_key/1) |> Map.new(&best_holder/1)
    keys = result.rows |> Enum.map(&job_key/1) |> Enum.uniq()
    rows = for key <- keys, do: Map.delete(best[key], :taken_here)
    %{result | rows: rows, total: result.total - (length(result.rows) - length(rows))}
  end

  defp job_key(%{id: id, inserted_at: inserted_at, worker: worker}), do: {id, inserted_at, worker}
  defp job_key(row), do: row

  defp best_holder({key, rows}), do: {key, Enum.min_by(rows, &holder_rank/1)}

  defp holder_rank(%{holder: "running"}), do: 0
  defp holder_rank(%{taken_here: true}), do: 1
  defp holder_rank(%{holder: "orphaned"}), do: 2
  defp holder_rank(%{holder: "node_not_seen"}), do: 3
  defp holder_rank(_row), do: 4

  defp metrics_function(module) when is_atom(module) and module != nil, do: {module, :metrics}
  defp metrics_function(function_or_nil), do: function_or_nil

  # Every node's rows of the same rank together, each node's in its own order.
  defp by_rank(result) do
    rows = result.rows |> Enum.sort_by(& &1.rank) |> Enum.map(&Map.delete(&1, :rank))
    %{result | rows: rows}
  end

  defp phoenix_order("live_views", 0), do: :memory
  defp phoenix_order("live_views", _window), do: :memory_delta
  defp phoenix_order("channels", _window), do: :count
  defp phoenix_order("pubsub", _window), do: :subscribers
  defp phoenix_order(_show, _window), do: nil

  defp on_nodes(args, opts, function, function_args, window) do
    {nodes, errors} = resolve_nodes(args["nodes"])

    {module, function} = collector(function)

    results =
      if nodes == [],
        do: [],
        else: :erpc.multicall(nodes, module, function, function_args, opts[:timeout] + window)

    nodes
    |> Enum.zip(results)
    |> Enum.reduce(%{rows: [], total: 0, notes: [], errors: errors, truncated: false}, fn
      {node, {:ok, result}}, acc ->
        %{
          acc
          | rows: acc.rows ++ result.rows,
            total: acc.total + result.total,
            notes: Enum.uniq(acc.notes ++ result.notes),
            errors: acc.errors ++ node_errors(node, result),
            truncated: acc.truncated or Map.get(result, :truncated, false)
        }

      {node, error}, acc ->
        %{acc | errors: acc.errors ++ [%{node: to_string(node), error: format_error(error)}]}
    end)
  end

  defp node_errors(node, result),
    do: for(error <- Map.get(result, :errors, []), do: %{node: to_string(node), error: error})

  defp collector({module, function}), do: {module, function}
  defp collector(function), do: {Collect, function}

  defp resolve_nodes(nil), do: {[node()], []}
  defp resolve_nodes([]), do: {[node()], []}
  defp resolve_nodes(["all"]), do: {[node() | Node.list()], []}

  defp resolve_nodes(names) do
    known = Map.new([node() | Node.list()], &{to_string(&1), &1})

    names
    |> Enum.uniq()
    |> Enum.reduce({[], []}, fn name, {nodes, errors} ->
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

  defp sort(result, field, direction \\ :desc),
    do: %{result | rows: Collect.sort_rows(result.rows, field, direction)}

  # A row's lists, such as an exhausted pool's holders and waiters or a node's
  # applications or disks, can outgrow the byte cap, which would drop the row.
  # While the rows together pass the cap, the longest of the largest row's
  # `lists` is halved; the rows' counts always stay. On a tie the first of
  # `lists` goes first, so a pool keeps a holder while it can.
  defp fit_lists(result, lists, note, opts) do
    sized = result.rows |> Enum.take(opts[:max_rows]) |> Enum.map(&{&1, json_size(&1)})
    {rows, cut?} = fit_rows(sized, lists, opts[:max_bytes], false)

    if cut?,
      do: %{result | rows: rows, truncated: true, notes: result.notes ++ [note]},
      else: %{result | rows: rows}
  end

  # Sized as take_bytes/2 counts them.
  defp fit_rows(sized, lists, max_bytes, cut?) do
    total = Enum.sum_by(sized, fn {_row, size} -> size + 1 end) + 1

    cuttable =
      for {{row, size}, index} <- Enum.with_index(sized),
          Enum.any?(lists, &(Map.fetch!(row, &1) not in [nil, []])),
          do: {size, index}

    if total > max_bytes and cuttable != [] do
      {_size, index} = Enum.max(cuttable)
      {row, _size} = Enum.at(sized, index)
      row = halve_longest(row, lists)
      sized |> List.replace_at(index, {row, json_size(row)}) |> fit_rows(lists, max_bytes, true)
    else
      {Enum.map(sized, &elem(&1, 0)), cut?}
    end
  end

  defp json_size(row), do: byte_size(JSON.encode!(jsonify(row)))

  defp halve_longest(row, lists) do
    longest = Enum.max_by(lists, &length(Map.fetch!(row, &1) || []))
    Map.update!(row, longest, &Enum.take(&1, div(length(&1), 2)))
  end

  defp reply({:ok, result}, session),
    do: {:reply, result |> Map.delete(:total) |> Phantom.Tool.structured(), session}

  defp reply({:error, message}, session), do: {:reply, Phantom.Tool.error(message), session}

  # Cuts the rows to the row and byte caps.
  defp result(result, opts, notes) do
    limit = opts[:max_rows]
    rows = result.rows |> Enum.take(limit) |> Enum.map(&jsonify/1)
    {rows, bytes_cut?} = take_bytes(rows, opts[:max_bytes])
    shown = length(rows)
    truncated = Map.get(result, :truncated, false) or bytes_cut? or result.total > shown

    notes =
      if truncated,
        do: notes ++ result.notes ++ ["Showing #{shown} of #{result.total} rows."],
        else: notes ++ result.notes

    {:ok,
     %{
       rows: rows,
       total: result.total,
       truncated: truncated,
       notes: notes,
       errors: result.errors
     }}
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

  # A process as well to time that one alone.
  defp trace_target("durations", %{"module" => _} = args) do
    with {:ok, module} <- trace_target("calls", args),
         {:ok, process} <- traced_process(args) do
      {:ok, %{module: module, process: process}}
    end
  end

  defp trace_target(mode, _args) when mode in ["calls", "durations"],
    do: {:error, "Mode #{mode} needs a module."}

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

  defp traced_process(%{"process" => _} = args), do: trace_target("process", args)
  defp traced_process(_args), do: {:ok, :all}

  defp gen_server_module(pid, ref) do
    with {_, {module, :init, 1}} <- Process.info(pid, {:dictionary, :"$initial_call"}),
         true <- gen_server?(module) do
      {:ok, module}
    else
      _ -> {:error, "#{ref} isn't a GenServer."}
    end
  end

  defp gen_server?(module) do
    attributes = module.module_info(:attributes)

    behaviours =
      Keyword.get_values(attributes, :behaviour) ++ Keyword.get_values(attributes, :behavior)

    Enum.any?(List.flatten(behaviours), &(&1 in [GenServer, :gen_server]))
  end

  ## Eval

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
