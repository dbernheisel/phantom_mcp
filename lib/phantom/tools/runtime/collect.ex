defmodule Phantom.Tools.Runtime.Collect do
  @moduledoc false

  # Runs on each observed node, called over `:erpc` in a process of its own.
  # Reads metadata only: never process state, process dictionaries (beyond
  # proc_lib's `$initial_call`, `$ancestors` and `$process_label`, and
  # DBConnection's `:connection_module`) or what's in a table (beyond the waiters in a
  # DBConnection pool's queue).
  #
  # Each collector returns `%{rows: rows, total: total, notes: notes}`, with
  # rows already filtered, sorted and cut to `limit`.

  alias Phantom.Tools.Runtime.ErrorBuffer
  alias Phantom.Tools.Runtime.PhoenixCollect
  alias Phantom.Tools.Runtime.TableCollect

  # How Mnesia stores those of its tables that are ETS tables.
  @in_ets [:ram_copies, :disc_copies]

  # The drivers of the default backend's sockets.
  @inet_drivers ~w[tcp_inet udp_inet sctp_inet]

  # runtime_errors' temporary buffer, while it listens on a node without one.
  @window_buffer Phantom.Tools.Runtime.ErrorBuffer.Window

  @memory_counts ~w[process_count port_count atom_count ets_count allocated_bytes
                    allocator_used_bytes io_input_bytes io_output_bytes run_queue
                    cpu_run_queue io_run_queue]a

  def memory(opts) do
    low_priority()
    first = memory_sample()

    row =
      if opts.window_ms > 0 do
        Process.sleep(opts.window_ms)
        second = memory_sample()
        Map.put(second, :delta, memory_delta(first, second))
      else
        first
      end

    row = if opts.allocators, do: row, else: Map.delete(row, :allocators)
    %{rows: [row], total: 1, notes: []}
  end

  def system(opts) do
    low_priority()
    loaded = Application.loaded_applications()
    started = MapSet.new(Application.started_applications(), &elem(&1, 0))
    {shown, notes} = loaded |> Enum.sort() |> cap(opts.max_collect, "applications")

    row = %{
      node: node(),
      otp_release: System.otp_release(),
      erts_version: to_string(:erlang.system_info(:version)),
      elixir_version: System.version(),
      phoenix_version: version(:phoenix),
      app: opts.app,
      app_version: version(opts.app),
      system_architecture: to_string(:erlang.system_info(:system_architecture)),
      env: Map.new(opts.env_keys, &{&1, System.get_env(&1)}),
      application_count: length(loaded),
      applications:
        for {name, description, vsn} <- shown do
          %{
            name: Atom.to_string(name),
            version: to_string(vsn),
            description: to_string(description),
            started: name in started
          }
        end
    }

    %{rows: [row], total: 1, notes: notes}
  end

  @process_measures ~w[memory total_heap_size reductions message_queue_len]a

  def processes(opts) do
    low_priority()
    apps = applications_by_master()
    {pids, notes} = cap(Process.list(), opts.max_collect, "processes")

    rows =
      sample(
        pids,
        &process_row(&1, apps),
        opts.window_ms,
        @process_measures
      )

    rows
    |> Enum.filter(&process_match?(&1, opts))
    |> group(opts.group_by, @process_measures)
    |> finish(opts, notes)
  end

  def process(pid) do
    items = [
      :registered_name,
      :initial_call,
      {:dictionary, :"$initial_call"},
      {:dictionary, :"$ancestors"},
      {:dictionary, :"$process_label"},
      :current_function,
      :current_stacktrace,
      :status,
      :links,
      :monitors,
      :monitored_by,
      :memory,
      :heap_size,
      :total_heap_size,
      :stack_size,
      :garbage_collection,
      :reductions,
      :message_queue_len,
      :trap_exit,
      :priority,
      :group_leader,
      :error_handler,
      :suspending
    ]

    case Process.info(pid, items) do
      nil ->
        nil

      info ->
        info = Map.new(info)
        ancestors = info |> Map.get({:dictionary, :"$ancestors"}) |> List.wrap()

        %{
          node: node(),
          pid: pid,
          registered_name: registered_name(info.registered_name),
          label: label(info),
          initial_call: initial_call(info),
          current_function: format_mfa(info.current_function),
          current_stacktrace: Enum.map(info.current_stacktrace, &format_entry/1),
          status: info.status,
          application: application(pid),
          ancestors: Enum.map(ancestors, &inspect/1),
          supervisor: ancestors |> List.first() |> then(&(&1 && inspect(&1))),
          links: Enum.map(info.links, &inspect/1),
          monitors: Enum.map(info.monitors, &monitored/1),
          monitored_by: Enum.map(info.monitored_by, &inspect/1),
          memory: info.memory,
          heap_size: info.heap_size,
          total_heap_size: info.total_heap_size,
          stack_size: info.stack_size,
          garbage_collection: Map.new(info.garbage_collection),
          reductions: info.reductions,
          message_queue_len: info.message_queue_len,
          trap_exit: info.trap_exit,
          priority: info.priority,
          group_leader: info.group_leader,
          error_handler: info.error_handler,
          suspending: Enum.map(info.suspending, &suspended/1)
        }
    end
  end

  # A port monitored by its name, which is always on this node, by its ID: a name alone
  # reads as a process's.
  defp monitored({:port, {name, _node} = target}) do
    case Process.whereis(name) do
      port when is_port(port) -> inspect(port)
      _closed_since -> inspect(target)
    end
  end

  defp monitored({_kind, target}), do: inspect(target)

  def ets(opts) do
    low_priority()
    {rows, notes} = ets_rows(opts)
    finish(rows, opts, notes)
  end

  @doc false
  def ets_rows(opts) do
    {tables, notes} = cap(:ets.all(), opts.max_collect, "tables")
    mnesia = TableCollect.mnesia_storage(@in_ets)

    rows =
      tables
      |> sample(&table_row(&1, mnesia), opts.window_ms, ~w[size memory]a)
      |> Enum.filter(&contains?(&1.name, opts.name))
      |> put_owner_names(opts.order_by)

    {rows, notes}
  end

  # A named table is listed by its name, and another by its ID.
  def ets_table(ref) do
    low_priority()
    mnesia = TableCollect.mnesia_storage(@in_ets)

    rows =
      for table <- :ets.all(),
          inspect(table) == ref,
          row = table_row(table, mnesia),
          do: Map.put(row, :fixed_by, fixed_by(table))

    %{rows: rows, total: length(rows), notes: []}
  end

  def ports(opts) do
    low_priority()
    ports = Port.list() ++ :socket.which_sockets()
    {ports, notes} = cap(ports, opts.max_collect, "ports and sockets")

    # A node on 0.10.0-rc.1 or earlier sends no `:window_ms`.
    ports
    |> port_rows(opts[:window_ms] || 0)
    |> Enum.filter(&contains?(&1.name, opts.name))
    |> finish(opts, notes)
  end

  def supervisors(opts) do
    low_priority()
    opts = Map.put(opts, :deadline, supervisors_deadline(opts.timeout))

    trees =
      for {app, _description, _vsn} <- Application.started_applications(),
          opts.application in [nil, to_string(app)],
          {top, _module} <- top_supervisor(app),
          do: {app, top, walk(top, app, 0, opts)}

    links = %{app: nil, master: nil, seen: MapSet.new(), left: opts.max_collect, cut?: false}

    {rows, %{cut?: cut?}} =
      Enum.flat_map_reduce(trees, links, fn {app, top, rows}, links ->
        master = :application_controller.get_master(app)
        links = %{links | app: app, master: master, seen: MapSet.new([top, master])}
        with_linked(rows, links, opts)
      end)

    {rows, notes} = cap(rows, opts.max_collect, "children")

    notes =
      if cut?,
        do: notes ++ ["Looked at the first #{opts.max_collect} links of workers only."],
        else: notes

    %{rows: Enum.take(rows, opts.limit), total: length(rows), notes: notes, truncated: cut?}
  end

  # Reads this node's ErrorBuffer after `window_ms`, or else listens that long
  # with a temporary one linked to this process, so a killed call removes its
  # logger handler too.
  def errors(opts) do
    low_priority()

    if :ets.whereis(opts.buffer) == :undefined,
      do: listen(opts),
      else: buffered_errors(opts)
  end

  def db_pools(opts) do
    low_priority()
    {tables, notes} = cap(:ets.all(), opts.max_collect, "tables")
    {queues, holders} = pool_tables(tables)
    {connections, notes} = pool_connections(queues, notes, opts.timeout)
    locks = first_locks(holders, opts.window_ms)
    owners_by_pool = holders |> Enum.flat_map(&holder_owner/1) |> Enum.group_by(&elem(&1, 0))
    held = &held_ms_at_least(&1, locks, opts.window_ms)

    rows =
      queues
      |> Enum.map(&pool_row(&1, owners_by_pool, connections, held, opts.limit))
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(&{&1.waiting, &1.in_use}, :desc)

    cut = Enum.filter(rows, &(&1.in_use > opts.limit or &1.waiting > opts.limit))

    notes =
      cond do
        rows == [] -> notes ++ ["No DBConnection pools are running on #{node()}."]
        cut == [] -> notes
        true -> notes ++ ["Listed at most #{opts.limit} holders and waiters of each pool."]
      end

    %{
      rows: Enum.take(rows, opts.limit),
      total: length(rows),
      notes: notes,
      truncated: cut != []
    }
  end

  ## System

  defp version(app) do
    case Application.spec(app, :vsn) do
      nil -> nil
      vsn -> to_string(vsn)
    end
  end

  ## Memory

  defp memory_sample do
    allocators = allocators()
    {{:input, input}, {:output, output}} = :erlang.statistics(:io)
    # The last run queue is the dirty I/O schedulers'; the others are CPU bound.
    {cpu_queues, [io_queue]} = Enum.split(:erlang.statistics(:run_queue_lengths_all), -1)
    cpu_queue = Enum.sum(cpu_queues)

    %{
      node: node(),
      memory: Map.new(:erlang.memory()),
      process_count: :erlang.system_info(:process_count),
      process_limit: :erlang.system_info(:process_limit),
      port_count: :erlang.system_info(:port_count),
      port_limit: :erlang.system_info(:port_limit),
      atom_count: :erlang.system_info(:atom_count),
      atom_limit: :erlang.system_info(:atom_limit),
      ets_count: :erlang.system_info(:ets_count),
      ets_limit: :erlang.system_info(:ets_limit),
      allocated_bytes: Enum.sum_by(allocators, & &1.allocated_bytes),
      allocator_used_bytes: Enum.sum_by(allocators, & &1.used_bytes),
      allocators: allocators,
      io_input_bytes: input,
      io_output_bytes: output,
      run_queue: cpu_queue + io_queue,
      cpu_run_queue: cpu_queue,
      io_run_queue: io_queue,
      uptime_ms: :erlang.statistics(:wall_clock) |> elem(0)
    }
  end

  defp memory_delta(first, second) do
    memory = Map.new(second.memory, fn {key, value} -> {key, value - first.memory[key]} end)
    counts = Map.new(@memory_counts, &{&1, Map.fetch!(second, &1) - Map.fetch!(first, &1)})
    Map.put(counts, :memory, memory)
  end

  # Memory each allocator took from the OS in carriers, the part of it in use
  # by blocks, and its maximum since the node started. `:mbcs_pool` has the
  # mostly empty carriers that a scheduler gave up for any to take, which
  # `:mbcs` no longer counts.
  defp allocators do
    rows = Enum.map(:erlang.system_info(:alloc_util_allocators), &allocator/1)
    Enum.sort_by(rows, & &1.allocated_bytes, :desc)
  end

  defp allocator(name) do
    {allocated, used, highest} =
      for {:instance, _, props} <- List.wrap(:erlang.system_info({:allocator, name})),
          {kind, stats} when kind in [:mbcs, :sbcs, :mbcs_pool] <- props,
          reduce: {0, 0, 0} do
        {allocated, used, highest} ->
          {current, max} = carriers_size(stats)
          {allocated + current, used + blocks_size(stats), highest + max}
      end

    # The pool has no maximum of its own, so the sum can be below the current size.
    %{
      name: name,
      allocated_bytes: allocated,
      used_bytes: used,
      max_allocated_bytes: max(highest, allocated)
    }
  end

  defp carriers_size(stats) do
    case List.keyfind(stats, :carriers_size, 0) do
      {:carriers_size, current, _since_last_call, max} -> {current, max}
      {:carriers_size, current} -> {current, 0}
      nil -> {0, 0}
    end
  end

  defp blocks_size(stats) do
    case List.keyfind(stats, :blocks, 0) do
      {:blocks, types} when is_list(types) ->
        Enum.sum_by(types, fn {_type, values} -> values |> List.keyfind(:size, 0) |> elem(1) end)

      _ ->
        0
    end
  end

  ## Processes

  defp process_row(pid, apps) do
    items = [
      :registered_name,
      :initial_call,
      {:dictionary, :"$initial_call"},
      {:dictionary, :"$process_label"},
      :current_function,
      :status,
      :group_leader,
      :memory,
      :total_heap_size,
      :reductions,
      :message_queue_len
    ]

    case Process.info(pid, items) do
      nil ->
        nil

      info ->
        info = Map.new(info)

        %{
          node: node(),
          pid: pid,
          registered_name: registered_name(info.registered_name),
          label: label(info),
          initial_call: initial_call(info),
          current_function: format_mfa(info.current_function),
          status: info.status,
          application: apps |> Map.get(info.group_leader) |> then(&(&1 && to_string(&1))),
          memory: info.memory,
          total_heap_size: info.total_heap_size,
          reductions: info.reductions,
          message_queue_len: info.message_queue_len
        }
    end
  end

  # A node on 0.10.0-rc.1 or earlier sends no `:live_view` or `:name`.
  defp process_match?(row, opts) do
    contains?(row.registered_name, opts.registered_name) and
      contains?(row.initial_call, opts.initial_call) and
      opts.application in [nil, row.application] and
      runs_live_view?(row.label, opts[:live_view]) and
      named?(row, opts[:name])
  end

  defp named?(_row, nil), do: true

  defp named?(row, name) do
    name = String.downcase(name)

    Enum.any?(
      [row.label, row.registered_name, row.initial_call],
      &(&1 != nil and contains?(String.downcase(&1), name))
    )
  end

  # LiveView labels its processes `{Phoenix.LiveView, view, topic}`.
  defp runs_live_view?(_label, nil), do: true
  defp runs_live_view?(nil, _live_view), do: false

  defp runs_live_view?(label, live_view),
    do: String.starts_with?(label, "{Phoenix.LiveView, #{live_view}, ")

  defp applications_by_master do
    for {app, _, _} <- Application.started_applications(),
        master <- [:application_controller.get_master(app)],
        is_pid(master),
        into: %{},
        do: {master, app}
  end

  defp application(pid) do
    case :application.get_application(pid) do
      {:ok, app} -> to_string(app)
      :undefined -> nil
    end
  end

  defp initial_call(info) do
    case Map.get(info, {:dictionary, :"$initial_call"}) do
      {_, _, _} = mfa -> format_mfa(mfa)
      _ -> format_mfa(info.initial_call)
    end
  end

  defp suspended({pid, active, outstanding}),
    do: %{process: pid, active: active, outstanding: outstanding}

  defp label(%{{:dictionary, :"$process_label"} => label}) when label in [:undefined, nil],
    do: nil

  defp label(%{{:dictionary, :"$process_label"} => label}), do: format_label(label)

  @doc "A process's label as text. It can be any term, so a long one is cut."
  # The ID of a LiveView's socket holds the login token of `phx.gen.auth`.
  def format_label({Phoenix.Socket, handler, "" <> id}),
    do: inspect({Phoenix.Socket, handler, PhoenixCollect.mask_topic(id)})

  def format_label(label), do: inspect(label, limit: 20, printable_limit: 200)

  @doc "The label of a process of this node, or nil."
  def label_of(pid) when is_pid(pid) and node(pid) == node() do
    case Process.info(pid, [{:dictionary, :"$process_label"}]) do
      nil -> nil
      info -> info |> Map.new() |> label()
    end
  end

  def label_of(_not_here), do: nil

  # Tuples nested deeper than this, and elements past this many, aren't shown.
  @label_depth 3
  @label_size 8

  # What labels that differ only in an ID have in common, to group them by:
  # their atoms, module names among them, and the tuples around those.
  def mask_label(label, depth \\ 0)
  def mask_label(label, _depth) when is_atom(label), do: inspect(label)

  def mask_label(label, depth) when is_tuple(label) and depth < @label_depth do
    shown = min(tuple_size(label), @label_size)
    masked = for index <- 0..(shown - 1)//1, do: mask_label(elem(label, index), depth + 1)
    more = if tuple_size(label) > shown, do: ["..."], else: []
    "{" <> Enum.join(masked ++ more, ", ") <> "}"
  end

  def mask_label(_label, _depth), do: "*"

  defp registered_name([]), do: nil
  defp registered_name(name), do: inspect(name)

  ## ETS

  defp table_row(table, mnesia) do
    case :ets.info(table) do
      :undefined ->
        nil

      info ->
        %{
          node: node(),
          name: inspect(info[:name]),
          id: inspect(info[:id]),
          owner: info[:owner],
          heir: if(is_pid(info[:heir]), do: info[:heir]),
          type: info[:type],
          protection: info[:protection],
          named_table: info[:named_table],
          mnesia_storage: mnesia[table],
          size: info[:size],
          memory: info[:memory] * :erlang.system_info(:wordsize)
        }
    end
  end

  defp fixed_by(table) do
    case :ets.info(table, :safe_fixed) do
      {_since, processes} -> for {pid, _times} <- processes, do: pid
      _not_fixed_or_gone -> []
    end
  end

  # Only this node can read them, and only a sort by owner needs every one.
  defp put_owner_names(rows, :owner) do
    names = rows |> Enum.map(& &1.owner) |> Enum.uniq() |> Map.new(&{&1, owner_name(&1)})
    Enum.map(rows, &Map.put(&1, :owner_name, names[&1.owner]))
  end

  defp put_owner_names(rows, _order_by), do: rows

  # As the Runtime Dashboard names a process: its registered name, or what it runs.
  defp owner_name(pid) do
    case Process.info(pid, [:registered_name, :initial_call, {:dictionary, :"$initial_call"}]) do
      nil -> nil
      [{:registered_name, []}, initial, {_dictionary, proc_lib}] -> runs(proc_lib, initial)
      [{:registered_name, name} | _] -> registered_name(name)
    end
  end

  defp runs({:supervisor, name, 1}, _initial_call) when is_atom(name),
    do: name |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp runs({module, function, _arity}, _initial_call) when function in [:init, :mount],
    do: inspect(module)

  defp runs({_, _, _} = mfa, _initial_call), do: format_mfa(mfa)
  defp runs(_none, {:initial_call, mfa}), do: format_mfa(mfa)

  ## Ports

  defp port_rows(ports, 0), do: Enum.flat_map(ports, &port_row/1)

  # What's open in both reads. A rate is over the time between the two reads of that
  # port: with many ports, that's longer than the window.
  defp port_rows(ports, window_ms) do
    first =
      for port <- ports, {input, output} <- port_bytes(port), do: {port, input, output, now_us()}

    Process.sleep(window_ms)

    for {port, input, output, read_at} <- first, row <- port_row(port) do
      elapsed = now_us() - read_at
      input_delta = row.input - input
      output_delta = row.output - output

      Map.merge(row, %{
        input_delta: input_delta,
        output_delta: output_delta,
        input_per_s: per_s(input_delta, elapsed),
        output_per_s: per_s(output_delta, elapsed)
      })
    end
  end

  defp now_us, do: System.monotonic_time(:microsecond)

  defp per_s(bytes, elapsed_us), do: round(bytes * 1_000_000 / elapsed_us)

  # The bytes in and out since it opened, in a list, which is empty once it's closed.
  defp port_bytes(port) when is_port(port) do
    case Port.info(port, :name) do
      {:name, name} -> driver_bytes(port, to_string(name))
      nil -> []
    end
  end

  defp port_bytes(socket) do
    case :socket.info(socket) do
      %{counters: counters} -> [{counters.read_byte, sent(counters).bytes}]
      _closed -> []
    end
  end

  @doc false
  # What a socket of the `socket` backend sent. It counts files sent with sendfile apart,
  # and only once there is one.
  def sent(counters) do
    %{
      bytes: counters.write_byte + Map.get(counters, :sendfile_byte, 0),
      packets: counters.write_pkg + Map.get(counters, :sendfile_pkg, 0),
      largest: max(counters.write_pkg_max, Map.get(counters, :sendfile_pkg_max, 0))
    }
  end

  # Port.info/2 has no received bytes for a socket. Neither has the bytes of a file sent
  # with sendfile.
  defp driver_bytes(port, name) when name in @inet_drivers do
    case :inet.getstat(port, [:recv_oct, :send_oct]) do
      {:ok, stats} -> [{stats[:recv_oct], stats[:send_oct]}]
      {:error, _closed} -> []
    end
  end

  defp driver_bytes(port, _name) do
    with {:input, input} <- Port.info(port, :input),
         {:output, output} <- Port.info(port, :output),
         do: [{input, output}],
         else: (nil -> [])
  end

  @doc false
  # In a list, which is empty once it's closed.
  def port_row(port) when is_port(port) do
    with [_ | _] = info <- Port.info(port),
         {:queue_size, queue_size} <- Port.info(port, :queue_size),
         [{input, output}] <- driver_bytes(port, to_string(info[:name])) do
      name = program(info[:name])

      row =
        %{
          node: node(),
          port: port,
          socket: nil,
          name: name,
          registered_name: registered_name(info[:registered_name] || []),
          owner: info[:connected],
          os_pid: if(is_integer(info[:os_pid]), do: info[:os_pid]),
          input: input,
          output: output,
          queue_size: queue_size,
          local_address: address(:inet.sockname(port)),
          peer_address: address(:inet.peername(port))
        }

      [Map.merge(row, inet_socket(port, name))]
    else
      _ -> []
    end
  end

  # A socket of the `socket` backend isn't a port. Its metadata comes from the
  # socket itself: :gen_tcp_socket.info/1 would ask the process that wraps it,
  # and wait forever on a stuck one.
  def port_row(socket) do
    with {:ok, meta} <- :socket.getopt(socket, {:otp, :meta}),
         %{owner: pid} = info when is_pid(pid) <- :socket.info(socket) do
      module = socket_module(meta, info.type)

      [
        %{
          node: node(),
          port: nil,
          socket: socket_ref(socket),
          name: to_string(module),
          registered_name: nil,
          state: Enum.uniq(info.rstates ++ info.wstates),
          type: info.type,
          module: module,
          owner: socket_owner(module, pid),
          os_pid: nil,
          input: info.counters.read_byte,
          output: sent(info.counters).bytes,
          queue_size: nil,
          local_address: address(:socket.sockname(socket)),
          peer_address: address(:socket.peername(socket))
        }
      ]
    else
      _ -> []
    end
  end

  @doc false
  def socket_ref(socket), do: to_string(:socket.to_list(socket))

  # The name of a port that runs a command is all of it, and its arguments can
  # hold a secret. A path that's a file has none, whatever is in it.
  defp program(name) do
    # The bytes the port was opened with, not characters.
    bytes = :erlang.list_to_binary(name)
    name = if String.valid?(bytes), do: bytes, else: List.to_string(name)

    case name |> String.trim_leading() |> String.split(~r/[\s<>|&;()`]+/, parts: 2) do
      [program] -> program
      [program, _arguments] -> if executable?(bytes), do: name, else: program <> " …"
    end
  end

  defp executable?(path),
    do: Path.type(path) == :absolute and File.regular?(path, [:raw])

  # Only :gen_tcp and :gen_udp set a socket's meta.
  defp socket_module(%{}, :stream), do: :gen_tcp_socket
  defp socket_module(%{}, :dgram), do: :gen_udp_socket
  defp socket_module(_meta, _type), do: :socket

  # :gen_tcp and :gen_udp wrap a socket in a process, which monitors only the
  # socket's owner.
  defp socket_owner(:socket, pid), do: pid

  defp socket_owner(_module, wrapper) do
    case Process.info(wrapper, :monitors) do
      {:monitors, [process: owner]} -> owner
      _ -> wrapper
    end
  end

  defp inet_socket(port, name) when name in @inet_drivers do
    type = with {_family, type} <- ok_or_nil(:prim_inet.gettype(port)), do: type

    %{
      state: ok_or_nil(:prim_inet.getstatus(port)),
      type: type,
      module: ok_or_nil(:inet_db.lookup_socket(port))
    }
  end

  defp inet_socket(_port, _name), do: %{state: nil, type: nil, module: nil}

  defp ok_or_nil({:ok, value}), do: value
  defp ok_or_nil(_error), do: nil

  defp address({:ok, %{family: :local, path: path}}), do: to_string(path)
  defp address({:ok, %{addr: ip, port: port}}), do: address({:ok, {ip, port}})
  defp address({:ok, {:local, path}}), do: to_string(path)
  defp address({:ok, {ip, port}}) when is_tuple(ip), do: "#{:inet.ntoa(ip)}:#{port}"
  defp address(_), do: nil

  ## Errors

  defp buffered_errors(opts) do
    Process.sleep(opts.window_ms || 0)

    case ErrorBuffer.read(opts.buffer) do
      {:ok, read} -> group_errors(read, opts, kept_note(read))
      :error -> %{rows: [], total: 0, notes: ["The ErrorBuffer on #{node()} stopped."]}
    end
  end

  defp listen(%{window_ms: 0} = opts), do: %{rows: [], total: 0, notes: [no_buffer_note(opts, 0)]}

  defp listen(opts) do
    window = opts.window_ms || opts.default_window_ms

    case ErrorBuffer.start_link(name: @window_buffer, max_errors: opts.max_events) do
      {:ok, pid} ->
        Process.sleep(window)
        {:ok, read} = ErrorBuffer.read(@window_buffer)
        GenServer.stop(pid)
        group_errors(read, opts, [no_buffer_note(opts, window) | kept_note(read)])

      {:error, {:already_started, _pid}} ->
        note = "runtime_errors is already listening on #{node()}. Try again when it ends."
        %{rows: [], total: 0, notes: [note, no_buffer_note(opts, 0)]}
    end
  end

  defp no_buffer_note(opts, window) do
    "No #{inspect(opts.buffer)} runs on #{node()}, so only errors logged in the " <>
      "#{window} ms it listened are here. Add Phantom.Tools.Runtime.ErrorBuffer to " <>
      "your supervision tree to keep them."
  end

  defp kept_note(%{logged: logged, max: max}) when logged > max,
    do: ["#{node()} logged #{logged} errors; the buffer keeps the latest #{max}."]

  defp kept_note(_read), do: []

  defp group_errors(%{errors: errors}, opts, notes) do
    errors
    |> Enum.group_by(&{&1.who_key, &1.where, &1.why_key})
    |> Enum.map(fn {_key, [first | _] = group} ->
      latest = List.last(group)

      %{
        node: node(),
        who: latest.who,
        where: latest.where,
        why: latest.why,
        level: latest.level,
        count: length(group),
        processes: group |> Enum.uniq_by(& &1.pid) |> length(),
        first_at: timestamp(first.time),
        last_at: timestamp(latest.time),
        stacktrace: latest.stacktrace
      }
    end)
    |> finish(opts, notes)
  end

  defp timestamp(microseconds),
    do: microseconds |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

  ## Supervisors

  defp top_supervisor(app) do
    with master when is_pid(master) <- :application_controller.get_master(app),
         {top, module} when is_pid(top) <- :application_master.get_child(master) do
      [{top, module}]
    else
      _ -> []
    end
  end

  defp walk(supervisor, app, depth, opts) do
    case children_in_time(supervisor, opts) do
      {:ok, children} ->
        Enum.flat_map(children, fn {id, child, type, modules} ->
          row = %{
            node: node(),
            application: to_string(app),
            supervisor: supervisor_name(supervisor),
            depth: depth,
            id: inspect(id),
            pid: if(is_pid(child), do: child),
            status: child_status(child),
            type: type,
            module: child_module(modules),
            label: label_of(child),
            linked_to: nil,
            error: nil
          }

          if type == :supervisor and is_pid(child) and depth < opts.max_depth and
               supervisor?(child),
             do: [row | walk(child, app, depth + 1, opts)],
             else: [row]
        end)

      {:error, reason} ->
        [
          %{
            node: node(),
            application: to_string(app),
            supervisor: supervisor_name(supervisor),
            depth: depth,
            id: nil,
            pid: nil,
            status: nil,
            type: nil,
            module: nil,
            label: nil,
            linked_to: nil,
            error: reason
          }
        ]
    end
  end

  # Each supervisor has a tenth of the node's timeout to answer, within the
  # half that they share, so stuck ones cost a row each, not the node's answer.
  defp children_in_time(supervisor, opts) do
    case min(div(opts.timeout, 10), time_left(opts.deadline)) do
      0 -> {:error, "not asked, as other supervisors took too long"}
      timeout -> which_children(supervisor, timeout)
    end
  end

  # Puts under each worker the processes linked to it that no supervisor
  # started, and under those their own. Each is listed once. `links.seen` has
  # every process of the tree, so it's filled before any link is followed.
  # Every link read counts against `links.left`; at 0, no more are, and `cut?`
  # says that some were left.
  defp with_linked(rows, links, opts) do
    seen = for %{pid: pid} when is_pid(pid) <- rows, into: links.seen, do: pid

    Enum.flat_map_reduce(rows, %{links | seen: seen}, fn
      %{type: :worker, pid: pid} = row, links when is_pid(pid) ->
        {linked, links} = linked(pid, row.depth, links, opts)
        {[row | linked], links}

      row, links ->
        {[row], links}
    end)
  end

  defp linked(_pid, depth, links, %{max_depth: max_depth}) when depth >= max_depth,
    do: {[], links}

  defp linked(_pid, _depth, %{left: 0} = links, _opts), do: {[], %{links | cut?: true}}

  defp linked(pid, depth, links, opts) do
    pid
    |> links()
    |> Enum.flat_map_reduce(links, fn
      _link, %{left: 0} = links -> {:halt, %{links | cut?: true}}
      link, links -> helper(link, pid, depth + 1, %{links | left: links.left - 1}, opts)
    end)
  end

  defp helper(pid, linked_to, depth, links, opts) do
    if helper?(pid, links) do
      links = %{links | seen: MapSet.put(links.seen, pid)}
      {rows, links} = below_helper(pid, depth, links, opts)
      {[linked_row(pid, linked_to, depth, links.app) | rows], links}
    else
      {[], links}
    end
  end

  defp below_helper(pid, depth, links, opts) do
    if supervisor?(pid) and depth < opts.max_depth,
      do: pid |> walk(links.app, depth + 1, opts) |> with_linked(links, opts),
      else: linked(pid, depth, links, opts)
  end

  defp linked_row(pid, linked_to, depth, app) do
    %{
      node: node(),
      application: to_string(app),
      supervisor: nil,
      depth: depth,
      id: nil,
      pid: pid,
      status: child_status(pid),
      type: :linked,
      module: initial_module(pid),
      label: label_of(pid),
      linked_to: linked_to,
      error: nil
    }
  end

  defp links(pid) do
    case Process.info(pid, :links) do
      {:links, links} -> links
      nil -> []
    end
  end

  # A process of the same application that isn't in the tree, nor the child of
  # a supervisor that wasn't walked, such as one below `max_depth`. A link can
  # also be to a port or to a process on another node.
  defp helper?(pid, links) when is_pid(pid) and node(pid) == node() do
    not MapSet.member?(links.seen, pid) and
      case Process.info(pid, [:group_leader, :parent]) do
        [group_leader: leader, parent: parent] ->
          leader == links.master and not supervisor?(parent)

        nil ->
          false
      end
  end

  defp helper?(_link, _links), do: false

  # A process running a plain function has no module of its own to show.
  defp initial_module(pid) do
    case Process.info(pid, [:initial_call, {:dictionary, :"$initial_call"}]) do
      [_, {_, {module, _, _}}] -> inspect(module)
      [{:initial_call, {module, _, _}}, _] when module != :erlang -> inspect(module)
      _ -> nil
    end
  end

  # Only an OTP supervisor answers :which_children; another process that a
  # child spec calls a supervisor could crash on it. An exit reason can hold a
  # process's state, so only its class is reported.
  defp which_children(supervisor, timeout) do
    if supervisor?(supervisor),
      do: {:ok, :gen_server.call(supervisor, :which_children, timeout)},
      else: {:error, "not an OTP supervisor"}
  catch
    :exit, {:timeout, _} -> {:error, "timed out listing children"}
    :exit, {:noproc, _} -> {:error, "no longer running"}
    :exit, _reason -> {:error, "could not list children"}
  end

  defp supervisor?(pid) when is_pid(pid) and node(pid) == node() do
    case Process.info(pid, {:dictionary, :"$initial_call"}) do
      {_, {module, _, _}} -> module in [:supervisor, DynamicSupervisor]
      _ -> false
    end
  end

  # A parent can be `:undefined`, or a process on another node.
  defp supervisor?(_other), do: false

  defp supervisor_name(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> inspect(name)
      _ -> inspect(pid)
    end
  end

  defp child_status(pid) when is_pid(pid), do: "running"
  defp child_status(status), do: to_string(status)

  defp child_module([module | _]), do: inspect(module)
  defp child_module(_), do: nil

  ## Connection pools

  # Internal to DBConnection 2.x, whose pool Postgrex and Ecto use. The pool
  # keeps a queue table it owns. Each connected connection lives in a holder
  # table whose heir is the pool: the pool owns an idle one, the caller that
  # checked it out owns one in use, and the connection process owns one only
  # between making it and handing it to the pool. A connection that is
  # connecting, waiting to retry, or being pinged after idling has no holder:
  # those are counted from the child ids, `{module, pool, index}`, of the
  # supervisor DBConnection starts the pool's connections under. While no connection is idle, the
  # queue's keys are the callers waiting, `{sent_ms, unique, {pid, ref}}`,
  # oldest first. A holder's `:conn` record keeps, as its 5th element, the
  # monitor ref of the checkout that holds it, or nil while checked in. Only
  # those keys and that ref are read, never the rest of a holder, which holds
  # the connection's state.
  @pool_queue DBConnection.ConnectionPool.Queue
  @holder DBConnection.Holder
  @pool_supervisor DBConnection.ConnectionPool.Supervisor
  @waiter_keys [{{{:"$1", :_, {:"$2", :_}}}, [], [{{:"$1", :"$2"}}]}]
  @waiter_count [{{{:_, :_, {:_, :_}}}, [], [true]}]

  defp pool_tables(tables) do
    Enum.reduce(tables, {[], []}, fn table, {queues, holders} ->
      case :ets.info(table, :name) do
        @pool_queue -> {[table | queues], holders}
        @holder -> {queues, [table | holders]}
        _ -> {queues, holders}
      end
    end)
  end

  # The number of connection processes of each pool, connected or not. All
  # the calls to supervisors share half the node's timeout, so stuck
  # supervisors cost a note, not the node's answer.
  defp pool_connections([], notes, _timeout), do: {%{}, notes}

  defp pool_connections(_queues, notes, timeout) do
    deadline = supervisors_deadline(timeout)

    with top when is_pid(top) <- Process.whereis(@pool_supervisor),
         {:ok, supervisors} <- which_children(top, time_left(deadline)) do
      {counts, failed} =
        for {_id, supervisor, :supervisor, _modules} <- supervisors,
            is_pid(supervisor),
            reduce: {%{}, []} do
          {counts, failed} ->
            case which_children(supervisor, time_left(deadline)) do
              {:ok, children} -> {Enum.reduce(children, counts, &count_connection/2), failed}
              {:error, reason} -> {counts, [{supervisor, reason} | failed]}
            end
        end

      {counts, notes ++ uncounted_note(Enum.reverse(failed))}
    else
      nil -> {%{}, notes}
      {:error, reason} -> {%{}, notes ++ ["Couldn't list DBConnection's pools: #{reason}."]}
    end
  end

  defp supervisors_deadline(timeout),
    do: System.monotonic_time(:millisecond) + div(timeout, 2)

  defp time_left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp uncounted_note([]), do: []

  defp uncounted_note(failed) do
    supervisors = Enum.map_join(failed, ", ", &inspect(elem(&1, 0)))
    reasons = failed |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join("; ")
    ["Couldn't count the connections under #{supervisors}: #{reasons}."]
  end

  defp count_connection({{_module, pool, _index}, _pid, :worker, _}, counts) when is_pid(pool),
    do: Map.update(counts, pool, 1, &(&1 + 1))

  defp count_connection(_child, counts), do: counts

  # A table can go away between listing and reading it: :ets.info/2 then
  # returns :undefined.
  defp holder_owner(holder) do
    with pool when is_pid(pool) <- :ets.info(holder, :heir),
         owner when is_pid(owner) <- :ets.info(holder, :owner) do
      [{pool, owner, holder}]
    else
      _ -> []
    end
  end

  # Each held holder's checkout ref, then a wait of the window.
  defp first_locks(_holders, 0), do: %{}

  defp first_locks(holders, window_ms) do
    locks =
      for holder <- holders, lock <- [holder_lock(holder)], lock != nil, into: %{} do
        {holder, lock}
      end

    Process.sleep(window_ms)
    locks
  end

  # Copies only the ref out of the table, never the connection's state.
  defp holder_lock(holder) do
    :ets.lookup_element(holder, :conn, 5)
  rescue
    ArgumentError -> nil
  end

  # The same checkout ref at both ends of the window is one checkout.
  defp held_ms_at_least(holder, locks, window_ms) do
    case locks do
      %{^holder => lock} -> if holder_lock(holder) == lock, do: window_ms
      _ -> nil
    end
  end

  defp pool_row(queue, owners_by_pool, connections, held, limit) do
    with pool when is_pid(pool) <- :ets.info(queue, :owner),
         [_ | _] = info <- Process.info(pool, pool_items()) do
      info = Map.new(info)
      owners = owners_by_pool |> Map.get(pool, []) |> Enum.map(&Tuple.delete_at(&1, 0))
      # One its connection is still handing to the pool is idle too.
      {idle, in_use} =
        Enum.split_with(owners, fn {owner, _holder} ->
          owner == pool or connection_process?(owner)
        end)

      connected = length(owners)
      count = Map.get(connections, pool)

      {waiters, waiting} = waiters(queue, limit)
      ancestors = info |> Map.get({:dictionary, :"$ancestors"}) |> List.wrap()

      %{
        node: node(),
        pool: pool,
        name: registered_name(info.registered_name),
        supervisor: ancestors |> List.first() |> then(&(&1 && inspect(&1))),
        connection_module: connection_module(info),
        connections: count || connected,
        idle: length(idle),
        in_use: length(in_use),
        unconnected: count && max(count - connected, 0),
        waiting: waiting,
        longest_wait_ms: longest_wait(waiters),
        holders: holders(in_use, held, limit),
        waiters: waiters
      }
    else
      _ -> nil
    end
  end

  # Those held through the window first.
  defp holders(in_use, held, limit) do
    in_use
    |> Enum.map(fn {owner, holder} -> {owner, held.(holder)} end)
    |> Enum.sort_by(fn {_owner, held_ms} -> held_ms || -1 end, :desc)
    |> Enum.take(limit)
    |> Enum.flat_map(fn {owner, held_ms} -> pool_client(owner, %{held_ms_at_least: held_ms}) end)
  end

  defp pool_items,
    do: [:registered_name, {:dictionary, :"$ancestors"}, {:dictionary, :connection_module}]

  defp connection_module(%{{:dictionary, :connection_module} => module})
       when module != :undefined,
       do: module

  defp connection_module(_info), do: nil

  defp longest_wait([%{waited_ms: waited_ms} | _]), do: waited_ms
  defp longest_wait([]), do: nil

  defp connection_process?(pid) do
    match?(
      {_, {DBConnection.Connection, _, _}},
      Process.info(pid, {:dictionary, :"$initial_call"})
    )
  end

  defp waiters(queue, limit) do
    now = System.monotonic_time(:millisecond)

    listed =
      case :ets.select(queue, @waiter_keys, limit) do
        {keys, _continuation} -> keys
        :"$end_of_table" -> []
      end

    waiters =
      Enum.flat_map(listed, fn {sent_ms, pid} -> pool_client(pid, %{waited_ms: now - sent_ms}) end)

    {waiters, :ets.select_count(queue, @waiter_count)}
  rescue
    # The pool stopped and its queue went with it.
    ArgumentError -> {[], 0}
  end

  # A process holding or waiting for a connection, and where it is.
  defp pool_client(pid, fields) do
    items = [
      :registered_name,
      :initial_call,
      {:dictionary, :"$initial_call"},
      :current_stacktrace,
      :status,
      :message_queue_len
    ]

    case Process.info(pid, items) do
      nil ->
        []

      info ->
        info = Map.new(info)

        row = %{
          pid: pid,
          registered_name: registered_name(info.registered_name),
          initial_call: initial_call(info),
          current_stacktrace: Enum.map(info.current_stacktrace, &format_entry/1),
          status: info.status,
          message_queue_len: info.message_queue_len
        }

        [Map.merge(row, fields)]
    end
  end

  ## Shared

  @doc false
  # Lowers the priority of the collecting process so it yields to the app.
  def low_priority, do: Process.flag(:priority, :low)

  @doc false
  def cap(items, max, what) do
    case Enum.split(items, max) do
      {kept, []} -> {kept, []}
      {kept, _} -> {kept, ["Looked at the first #{max} #{what} only."]}
    end
  end

  # One sample, or two `window_ms` apart with `<field>_delta` values for
  # what was there in both.
  defp sample(items, row_fun, 0, _fields) do
    items |> Enum.map(row_fun) |> Enum.reject(&is_nil/1)
  end

  defp sample(items, row_fun, window_ms, fields) do
    first = for item <- items, row <- List.wrap(row_fun.(item)), into: %{}, do: {item, row}
    Process.sleep(window_ms)

    for item <- items, before <- List.wrap(first[item]), row <- List.wrap(row_fun.(item)) do
      Enum.reduce(fields, row, fn field, row ->
        Map.put(row, delta_key(field), Map.fetch!(row, field) - Map.fetch!(before, field))
      end)
    end
  end

  defp group(rows, nil, _fields), do: rows

  defp group(rows, by, fields) do
    for {key, members} <- Enum.group_by(rows, &Map.fetch!(&1, by)) do
      sums =
        for field <- fields ++ Enum.map(fields, &delta_key/1),
            Map.has_key?(hd(members), field),
            into: %{},
            do: {field, members |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()}

      Map.merge(sums, %{node: node(), key: key || "(none)", count: length(members)})
    end
  end

  @doc false
  def finish(rows, opts, notes) do
    sorted = sort_rows(rows, opts.order_by, opts[:direction] || :desc)
    %{rows: Enum.take(sorted, opts.limit), total: length(rows), notes: notes}
  end

  @doc false
  # On each node before the cut, and again once the nodes' rows are together. Rows
  # without a value are last either way.
  def sort_rows(rows, nil, _direction), do: rows

  def sort_rows(rows, field, direction) do
    {without, with_value} =
      rows |> Enum.map(&{sort_value(&1, field), &1}) |> Enum.split_with(&(elem(&1, 0) == nil))

    sorted = Enum.sort_by(with_value, &elem(&1, 0), direction)
    Enum.map(sorted ++ without, &elem(&1, 1))
  end

  defp sort_value(row, :owner), do: row[:owner_name]
  defp sort_value(row, :type), do: type(row)
  defp sort_value(row, :state), do: state(row.state)
  defp sort_value(row, :why), do: {row.why, row.who || ""}

  defp sort_value(row, field) when field in [:local_address, :peer_address],
    do: address_value(row[field])

  defp sort_value(row, field), do: row[field]

  # A port's type and state in the words the Runtime Dashboard has for them.
  defp type(%{local_address: "/" <> _}), do: "unix"
  defp type(%{type: :stream}), do: "tcp"
  defp type(%{type: :dgram}), do: "udp"
  defp type(%{type: type}), do: type && to_string(type)

  defp state(states) when states in [nil, []], do: nil

  defp state(states) do
    cond do
      :connected in states -> "connected"
      :listen in states or :listening in states -> "listening"
      :bound in states -> "bound"
      true -> Enum.join(states, ", ")
    end
  end

  # By the numbers of an IP address and its port, IPv4 first, and then paths.
  # A Unix socket without a path has a blank one.
  defp address_value(address) when address in [nil, ""], do: nil

  defp address_value(address) do
    with [_, ip, port] <- Regex.run(~r/^(.+):(\d+)$/, address),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(ip)),
         do: {tuple_size(ip), ip, String.to_integer(port)},
         else: (_path -> {:path, address, nil})
  end

  @doc false
  def delta_key(:memory), do: :memory_delta
  def delta_key(:total_heap_size), do: :total_heap_size_delta
  def delta_key(:reductions), do: :reductions_delta
  def delta_key(:message_queue_len), do: :message_queue_len_delta
  def delta_key(:size), do: :size_delta
  def delta_key(unmeasured), do: unmeasured

  @doc false
  def contains?(_value, nil), do: true
  def contains?(nil, _filter), do: false
  def contains?(value, filter), do: String.contains?(value, filter)

  def format_mfa({module, function, arity}) when is_integer(arity),
    do: Exception.format_mfa(module, function, arity)

  def format_mfa({module, function, args}) when is_list(args),
    do: Exception.format_mfa(module, function, length(args))

  def format_mfa(_), do: nil

  # A stacktrace entry with its arguments, if any, replaced by their count.
  def format_entry({module, function, args, location}) when is_list(args),
    do: format_entry({module, function, length(args), location})

  def format_entry(entry), do: Exception.format_stacktrace_entry(entry)
end
