defmodule Phantom.Dashboard.Findings do
  @moduledoc false
  # What's worth a look on the nodes, by fixed rules.
  #
  # `read/2` reads the nodes. The rest works on its readings: a list of each
  # node's name with a map of what `Phantom.Tools.Runtime` returned for it.

  import Phantom.Dashboard.Components,
    only: [count: 3, format_bytes: 1, format_number: 1, queue_level: 1]

  alias Phantom.Dashboard.DBPool
  alias Phantom.Dashboard.Page
  alias Phantom.Dashboard.ProcessReader
  alias Phantom.Dashboard.SupervisorTree
  alias Phantom.Tools.Runtime

  # As the Supervisors page: the runtime's own caps suit a model's context, and
  # an idle web server alone has more children.
  @caps [max_rows: 1_000, max_bytes: 500_000]
  @listed 100

  # Long enough for os_mon to count time on every CPU between its two samples.
  # It divides by that time.
  @cpu_ms 200

  # The runtime's words for a node that isn't there or takes too long.
  @no_answer ["timeout", "noconnection", "not connected"]

  # What has a limit, as the runtime, a finding and the page's summary name it,
  # and the page that shows it.
  @limits [
    {:atom, "Atoms", "atom", "overview", "Open Overview"},
    {:process, "Processes", "process", "processes", "Open Processes"},
    {:port, "Ports", "port", "ports", "Open Ports"},
    {:ets, "ETS tables", "ETS", "ets", "Open ETS"}
  ]
  @limit_counts %{
    atom: {:atom_count, :atom_limit},
    process: {:process_count, :process_limit},
    port: {:port_count, :port_limit},
    ets: {:ets_count, :ets_limit}
  }

  @areas [
    processes: {"message queues", "Message queues weren't"},
    supervisors: {"supervised processes", "Supervised processes weren't"},
    pools: {"database connections", "Database connections weren't"},
    cpu: {"CPU queues", "CPU queues weren't"},
    memory: {"memory", "Memory wasn't"},
    errors: {nil, "Errors weren't"}
  ]

  @doc "Reads what the rules need from each of `nodes`, all at once."
  def read(nodes, opts) do
    opts = Keyword.merge(@caps, opts)
    # Without a window, runtime_errors reads what its buffer keeps, and doesn't
    # listen on a node that has none.
    reads =
      [
        memory: {&Runtime.memory/2, %{}},
        processes: {&Runtime.processes/2, by("message_queue_len")},
        supervisors: {&Runtime.supervisors/2, %{}},
        os: {&Runtime.os/2, %{"window_ms" => Page.window_ms(opts, @cpu_ms)}},
        errors: {&Runtime.errors/2, Map.put(by("last_at"), "window_ms", 0)}
      ] ++ if(DBPool.available?(), do: [pools: {&Runtime.db_pool/2, %{}}], else: [])

    results =
      reads
      |> Task.async_stream(
        fn {read, {runtime_function, args}} ->
          {read, Map.new(Page.read_each(nodes, runtime_function, args, opts))}
        end,
        max_concurrency: length(reads),
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    for node <- nodes,
        do: {node, Map.new(results, fn {read, by_node} -> {read, by_node[node]} end)}
  end

  defp by(order), do: %{"order_by" => order, "limit" => @listed}

  @doc """
  The findings, worst first. Each has its `level`, `:hot`, `:warn` or nil, its
  `text`, in which a name is `{:code, name}`, the `page` behind it with the
  `process` to open there, and what it's `about`.
  """
  def all(readings) do
    answered = Enum.filter(readings, fn {_node, reads} -> answer(reads) == :ok end)

    rules = [&messages/1, &restarting/1, &waiting/1, &cpu/1, &limits/1]
    found = for rule <- rules, {node, reads} <- answered, found <- rule.(reads), do: {node, found}
    errors = for {node, reads} <- answered, found <- errors(reads), do: {node, found}

    (unanswered(readings) ++ found ++ memory(answered) ++ errors)
    |> Enum.map(fn {node, finding} ->
      Map.merge(%{node: node, process: nil, open: "Open Overview", page: "overview"}, finding)
    end)
    |> Enum.sort_by(&urgency/1)
  end

  defp urgency(%{level: :hot}), do: 0
  defp urgency(%{level: :warn}), do: 1
  defp urgency(%{level: nil}), do: 2

  # A node that fails one read and not another did answer.
  defp answer(reads) do
    if Enum.all?(reads, fn {_read, result} -> result.errors != [] end),
      do: {:error, hd(reads.memory.errors).error},
      else: :ok
  end

  ## The rules

  defp unanswered(readings) do
    for {node, reads} <- readings, {:error, error} when error in @no_answer <- [answer(reads)] do
      {node, %{about: :node, level: :hot, text: [{:code, node}, " doesn't answer"]}}
    end
  end

  defp messages(%{processes: %{rows: rows}}) do
    for %{message_queue_len: waiting} = row <- rows, level = queue_level(waiting) do
      %{
        about: :processes,
        level: level,
        text: [
          "#{format_number(waiting)} messages are waiting for ",
          {:code, ProcessReader.name(row)}
        ],
        page: "processes",
        process: row.registered_name || ProcessReader.local_pid(row.pid),
        open: "Open the process"
      }
    end
  end

  defp restarting(%{supervisors: %{rows: rows}}) do
    for row <- rows, SupervisorTree.restarting?(row) do
      %{
        about: :supervisors,
        level: :warn,
        text: [
          {:code, SupervisorTree.name(row)},
          " is restarting in ",
          {:code, row.application}
        ],
        page: "supervisors",
        open: "Open Supervisors"
      }
    end
  end

  defp waiting(%{pools: %{rows: pools}}) do
    for %{waiting: waiting} = pool when waiting > 0 <- pools do
      %{
        about: :pools,
        level: :warn,
        text: waiting_text(pool, {:code, DBPool.name(pool)}),
        page: "db-pool",
        open: "Open DB pool"
      }
    end
  end

  defp waiting(_no_db_connection), do: []

  defp waiting_text(%{connections: size, in_use: in_use} = pool, name)
       when in_use >= size and size > 1,
       do: ["All #{size} connections of ", name, " are in use and #{callers(pool)}"]

  defp waiting_text(pool, name) do
    [
      "#{callers(pool)} for a connection of ",
      name,
      ", with #{pool.in_use} of #{pool.connections} in use"
    ]
  end

  defp callers(%{waiting: waiting}), do: count(waiting, "caller waits", "callers wait")

  defp cpu(%{memory: %{rows: [%{cpu_run_queue: waiting}]}, os: %{rows: [%{cpu_count: cpus}]}})
       when is_integer(cpus) and waiting > 2 * cpus do
    text = "#{format_number(waiting)} processes wait for a CPU, and the node has #{cpus}"
    [%{about: :cpu, level: :warn, text: [text]}]
  end

  defp cpu(_fine_or_unread), do: []

  defp limits(%{memory: %{rows: [row]}}) do
    for {kind, name, _short, page, open} <- @limits,
        {count, limit} = used(row, kind),
        level = limit_level(count, limit) do
      text =
        "#{name} are at #{div(count * 100, limit)}% of their limit, " <>
          "#{format_number(count)} of #{format_number(limit)}"

      %{about: {:limit, kind}, level: level, text: [text], page: page, open: open}
    end
  end

  defp limits(_unread), do: []

  defp used(row, kind) do
    {count, limit} = @limit_counts[kind]
    {Map.fetch!(row, count), Map.fetch!(row, limit)}
  end

  defp limit_level(count, limit) when count * 100 >= limit * 95, do: :hot
  defp limit_level(count, limit) when count * 100 >= limit * 80, do: :warn
  defp limit_level(_count, _limit), do: nil

  defp memory(answered) do
    using = for {node, %{memory: %{rows: [row]}}} <- answered, do: {row.memory.total, node}

    case Enum.sort(using, :desc) do
      [{most, node}, {next, next_node} | _] when most > 2 * next ->
        text = [
          {:code, node},
          " uses #{format_bytes(most)} of memory, more than twice the next highest, " <>
            "#{format_bytes(next)} on ",
          {:code, next_node}
        ]

        [{node, %{about: :memory, level: nil, text: text}}]

      _close_or_alone ->
        []
    end
  end

  defp errors(%{errors: %{rows: rows}}) do
    for row <- rows do
      %{
        about: :errors,
        level: nil,
        text: error_text(row) ++ if(row.where, do: [" in ", {:code, row.where}], else: []),
        page: "errors",
        open: "Open Errors"
      }
    end
  end

  # One logged without a crash. The runtime doesn't keep what it said.
  defp error_text(%{why: "logged" <> _} = row), do: ["An error was logged #{times(row)}"]
  defp error_text(row), do: [{:code, row.why}, " happened #{times(row)}"]

  defp times(%{count: 1}), do: "once"
  defp times(%{count: count}), do: "#{format_number(count)} times"

  ## What was checked

  @doc """
  What to say below `findings`, the ones on the nodes read: what was `fine`, in
  a paragraph, and a sentence for each thing `unchecked`.
  """
  def checked(readings, findings) do
    answered = Enum.filter(readings, fn {_node, reads} -> answer(reads) == :ok end)
    about = MapSet.new(findings, & &1.about)

    missing =
      for {area, _names} <- @areas,
          {node, reads} <- answered,
          why = unchecked(area, reads, answered),
          do: {area, why, node}

    checked =
      for {area, _names} <- @areas,
          Enum.count(missing, &(elem(&1, 0) == area)) < length(answered),
          do: area

    fine = [
      if(findings == [], do: "Nothing found.", else: "Nothing else found."),
      if(length(answered) == length(readings), do: "Every node answered."),
      fine(checked -- MapSet.to_list(about), answered, about),
      if(:errors in checked and :errors not in about, do: "No errors were logged.")
    ]

    %{
      fine: fine |> Enum.reject(&is_nil/1) |> Enum.join(" "),
      unchecked:
        unreadable(readings) ++
          unchecked_sentences(missing, length(answered)) ++
          Enum.flat_map(answered, &cut/1)
    }
  end

  defp fine(areas, answered, about) do
    names = for area <- areas, {name, _not} = @areas[area], name, do: name
    limits = if limits_read?(answered), do: fine_limits(about), else: []

    case names ++ limits do
      [] -> nil
      names -> "#{upcase_first(list(names))} #{verb(names)} fine."
    end
  end

  defp verb(["memory"]), do: "is"
  defp verb(["the " <> limits]), do: if(String.ends_with?(limits, "limit"), do: "is", else: "are")
  defp verb(_names), do: "are"

  defp limits_read?(answered),
    do: Enum.any?(answered, fn {_node, reads} -> reads.memory.rows != [] end)

  defp fine_limits(about) do
    case for {kind, _name, short, _page, _open} <- @limits, {:limit, kind} not in about, do: short do
      [] -> []
      [short] -> ["the #{short} limit"]
      shorts -> ["the #{list(shorts, "")} limits"]
    end
  end

  defp list(names, comma \\ ",")
  defp list([name], _comma), do: name
  defp list([one, other], _comma), do: "#{one} and #{other}"

  defp list(names, comma) do
    {names, [last]} = Enum.split(names, -1)
    "#{Enum.join(names, ", ")}#{comma} and #{last}"
  end

  defp upcase_first(text) do
    {first, rest} = String.split_at(text, 1)
    String.upcase(first) <> rest
  end

  # Why a node that answered wasn't checked for something. Nil when it was.
  defp unchecked(:cpu, %{memory: %{errors: [_ | _]} = memory}, _answered), do: failure(memory)

  defp unchecked(:cpu, %{os: os}, _answered) do
    case os do
      %{errors: [_ | _]} ->
        failure(os)

      %{rows: [%{cpu_count: cpus}]} ->
        if cpus, do: nil, else: "os_mon doesn't say how many CPUs there are."

      %{rows: []} ->
        "os_mon isn't running. Add :os_mon to extra_applications in mix.exs."
    end
  end

  defp unchecked(:pools, reads, _answered) when not is_map_key(reads, :pools),
    do: "this application doesn't have DBConnection."

  defp unchecked(area, reads, answered) do
    case {area, Map.fetch!(reads, area)} do
      {_area, %{errors: [_ | _]} = result} ->
        failure(result)

      {:pools, %{rows: []}} ->
        "no connection pool runs."

      # It had nothing to say about a buffer without errors.
      {:errors, %{rows: [], notes: [_ | _]}} ->
        "no ErrorBuffer keeps them. Add Phantom.Tools.Runtime.ErrorBuffer to your " <>
          "supervision tree."

      {:memory, _result} ->
        if Enum.count(answered, fn {_node, reads} -> reads.memory.rows != [] end) < 2,
          do: "no other node answered."

      _checked ->
        nil
    end
  end

  defp failure(%{errors: [%{error: error} | _]}), do: "#{error}."

  defp unreadable(readings) do
    for {node, reads} <- readings,
        {:error, error} when error not in @no_answer <- [answer(reads)],
        do: "#{node} couldn't be read: #{error}"
  end

  defp unchecked_sentences(missing, answered) do
    missing
    |> Enum.chunk_by(fn {area, _why, _node} -> area end)
    |> Enum.flat_map(fn same_area ->
      same_area
      |> Enum.group_by(fn {area, why, _node} -> {area, why} end, &elem(&1, 2))
      |> Enum.map(fn {{area, why}, nodes} -> unchecked_sentence(area, why, nodes, answered) end)
    end)
  end

  defp unchecked_sentence(area, why, nodes, answered) do
    {_name, not_done} = @areas[area]
    done = if area == :memory and why =~ "no other", do: "compared", else: "checked"
    where = if length(nodes) < answered, do: " on #{list(nodes)}"
    "#{not_done} #{done}#{where}: #{why}"
  end

  # What the runtime's caps kept from being checked or listed.
  defp cut({node, reads}) do
    %{processes: processes, supervisors: supervisors, errors: errors} = reads
    stuck = Enum.count(supervisors.rows, & &1.error)

    # They're the busiest first, so the rest have fewer than the last one.
    more_waiting? = processes.truncated and length(messages(reads)) == length(processes.rows)

    [
      more_waiting? and
        "More processes on #{node} can have messages waiting than the " <>
          "#{length(processes.rows)} listed.",
      supervisors.total > length(supervisors.rows) and
        "Only the first #{format_number(length(supervisors.rows))} of " <>
          "#{format_number(supervisors.total)} supervised processes on #{node} were checked.",
      stuck > 0 and
        "#{count(stuck, "supervisor", "supervisors")} on #{node} didn't list " <>
          "#{if stuck == 1, do: "its", else: "their"} children.",
      errors.total > length(errors.rows) and
        "Only the latest #{length(errors.rows)} of #{format_number(errors.total)} kinds of " <>
          "errors on #{node} are listed."
    ]
    |> Enum.filter(& &1)
  end
end
