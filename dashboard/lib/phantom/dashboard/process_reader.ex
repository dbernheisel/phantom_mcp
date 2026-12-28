defmodule Phantom.Dashboard.ProcessReader do
  @moduledoc false
  # Reads processes one by one, each on the node it runs on: a process names
  # those around it by pids that mean something only there. All the reads of one
  # call share a deadline.

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  # What Phantom.Tools.Runtime waits by default.
  @timeout to_timeout(second: 5)

  # The runtime's own cap, 50 KB, drops a process that thousands monitor. One
  # with more than this comes back without its row too.
  @max_bytes 1_000_000

  # The busiest processes that a map draws.
  @busiest 5

  # How many are read for each way to be around a process, and how many names
  # a map shows of those around it in the same way.
  @max_read 50
  @max_names 8

  # How many are read, and drawn each as a box of its own, around the one process of a page.
  @max_drawn 250

  @doc """
  One process on each node, or an unnamed one on its own, and what's around it
  on the node picked. With all nodes picked, that's where it has the most
  messages waiting.

  Each row has its group leader as `leader`, and the one drawn has those around it as
  `members`, each as a map of its text as `label`, what opens it as `open` (`{:process, ref}`,
  `{:port, ref}`, or nil when nothing does) and the `node` it's on. One with a process label
  has that text as `lines` too. Its `drawn` has a group for each of them, for the map.
  """
  def on_each_node(%{"process" => ref, "nodes" => [picked]}, opts) do
    nodes = nodes_of(ref, picked)
    found = read(for(node <- nodes, do: {node, ref}), opts)
    rows = for node <- nodes, {:ok, row} <- [found[{node, ref}]], do: row

    errors =
      for node <- nodes,
          {:error, "" <> why} <- [found[{node, ref}]],
          do: %{node: node, error: why}

    too_large = for node <- nodes, found[{node, ref}] == {:error, :too_large}, do: node
    unknown = too_large ++ Enum.map(errors, & &1.node)
    absent = nodes -- (unknown ++ Enum.map(rows, & &1.node))

    drawn = drawn(rows, picked, nodes)
    relations = [:supervisor, :monitored_by, :links, :monitors]
    leaders = for row <- rows, do: {row.node, row.group_leader}
    found = read(leaders ++ targets(drawn, relations, @max_drawn), opts)
    found = Map.merge(found, nodes_of_unread(found, opts))
    drawn = drawn |> put_around(relations, found, @max_drawn) |> Enum.map(&put_drawn/1)

    {:ok,
     %{
       rows: Enum.map(rows, &Map.put(&1, :leader, member(&1.group_leader, &1, found))),
       total: length(rows),
       notes: Enum.map(too_large, &"#{&1}: the process has too many links and monitors to show."),
       errors: errors,
       asked: length(nodes),
       nodes: nodes,
       too_large: too_large,
       absent: if(picked in nodes, do: Enum.filter(absent, &(&1 == picked)), else: absent),
       drawn: List.first(drawn)
     }}
  end

  @doc "Whether it's a pid, which names a process on one node only."
  def pid?(ref), do: ref =~ ~r/^(#PID)?</

  defp nodes_of(ref, picked) do
    cond do
      not pid?(ref) -> Page.every_node(picked)
      picked == "all" -> [to_string(node())]
      true -> [picked]
    end
  end

  defp drawn(rows, "all", _nodes),
    do: rows |> Enum.sort_by(& &1.message_queue_len, :desc) |> Enum.take(1)

  defp drawn(rows, _picked, [_only]), do: rows
  defp drawn(rows, picked, _nodes), do: Enum.filter(rows, &(&1.node == picked))

  @doc """
  The busiest few of what `Phantom.Tools.Runtime.processes/2` ranks, each with
  who monitors it, and a note where that couldn't be read. Without messages
  waiting, a process isn't busy with them.
  """
  def busiest(args, opts) do
    with {:ok, result} <- Runtime.processes(Map.put(args, "limit", @busiest), opts) do
      rows =
        for row <- result.rows,
            args["order_by"] != "message_queue_len" or row.message_queue_len > 0,
            do: %{row | pid: local_pid(row.pid)}

      found = read(Enum.map(rows, &{&1.node, &1.pid}), opts)

      rows =
        for row <- rows,
            monitored_by = monitored_by(found[{row.node, row.pid}]),
            do: Map.merge(row, %{monitored_by: monitored_by, supervisor: nil})

      notes =
        for %{node: node, pid: pid} = row <- rows,
            {:error, why} when why != :not_running <- [found[{node, pid}]],
            do: "Couldn't read who monitors #{name(row)} on #{node}."

      around = rows |> targets([:monitored_by]) |> read(opts)
      {:ok, %{result | rows: put_around(rows, [:monitored_by], around), notes: notes}}
    end
  end

  defp monitored_by({:ok, row}), do: row.monitored_by
  defp monitored_by({:error, _why}), do: []

  @doc "Puts the name of each row's owner in it, as `owner_name`, if it has one."
  def put_owner_names(rows, opts) do
    found = read(for(%{owner: _pid} = row <- rows, do: owner(row)), opts)
    Enum.map(rows, &put_owner_name(&1, found))
  end

  defp put_owner_name(%{owner: _pid} = row, found) do
    {_node, pid} = owner = owner(row)

    case found[owner] do
      {:ok, process} -> Map.put(row, :owner_name, name(process))
      {:error, _why} -> Map.put(row, :owner_name, pid)
    end
  end

  defp put_owner_name(row, _found), do: row

  defp owner(row), do: {row.node, local_pid(row.owner)}

  @doc """
  Puts the processes around each ETS table in its row, as `on_each_node/2` does around a
  process: its owner, its heir, who has it fixed, and who is linked to its owner.
  """
  def put_around_tables(rows, opts) do
    owners = read(Enum.map(rows, &owner/1), opts)

    rows =
      for row <- rows do
        Map.merge(row, %{
          owner: local_pid(row.owner),
          heir: row.heir && local_pid(row.heir),
          fixed_by: Enum.map(row.fixed_by, &local_pid/1),
          owner_links: linked_processes(owners[owner(row)]),
          supervisor: nil,
          initial_call: nil
        })
      end

    relations = [:owner, :heir, :fixed_by, :owner_links]
    put_around(rows, relations, rows |> targets(relations) |> read(opts))
  end

  defp linked_processes({:ok, owner}), do: Enum.filter(owner.links, &pid?/1)
  defp linked_processes({:error, _why}), do: []

  @doc """
  A pid as its own node writes it, for the pid of a process on another node.

      iex> Phantom.Dashboard.ProcessReader.local_pid("#PID<21234.598.0>")
      "#PID<0.598.0>"
  """
  def local_pid(pid), do: String.replace(pid, ~r/^#PID<\d+\./, "#PID<0.")

  @doc """
  What to call a process: its label, with its registered name or its pid in parentheses.
  Without a label, its registered name, or what it runs.

      iex> Phantom.Dashboard.ProcessReader.name(%{label: "{:import_job, 42}", registered_name: "MyApp.Importer"})
      "{:import_job, 42} (MyApp.Importer)"

      iex> Phantom.Dashboard.ProcessReader.name(%{label: "{:import_job, 42}", registered_name: nil, pid: "#PID<21234.598.0>"})
      "{:import_job, 42} (#PID<0.598.0>)"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: "MyApp.Pricing", initial_call: nil})
      "MyApp.Pricing"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: "MyAppWeb.OrderLive.mount/3"})
      "MyAppWeb.OrderLive"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: ~s(:supervisor."Elixir.MyApp.Uploads"/1)})
      "MyApp.Uploads"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: ":erlang.apply/2"})
      ":erlang.apply/2"
  """
  def name(process), do: process |> name_lines() |> Enum.join(" ")

  @doc "The same for a box of a map, which has what's in parentheses on a line of its own."
  def name_lines(%{label: "" <> _} = process), do: label_lines(process, ref(process))
  def name_lines(%{registered_name: nil, initial_call: call}), do: [runs(call)]
  def name_lines(%{registered_name: name}), do: [name]

  defp runs(call) do
    call
    |> String.replace(~r/^:supervisor\.("Elixir\.)?(.+?)"?\/1$/, "\\2")
    |> String.replace(~r/\.(init|mount)\/\d$/, "")
  end

  @doc """
  The label of what has one, with `known_as` in parentheses, or else only `known_as`.

      iex> Phantom.Dashboard.ProcessReader.label_first(%{label: "{:import_job, 42}"}, "#PID<0.598.0>")
      "{:import_job, 42} (#PID<0.598.0>)"

      iex> Phantom.Dashboard.ProcessReader.label_first(%{label: nil}, "#PID<0.598.0>")
      "#PID<0.598.0>"
  """
  def label_first(%{label: "" <> label}, known_as), do: "#{label} (#{known_as})"
  # A node on an earlier phantom_mcp can send a row without `:label`.
  def label_first(_row, known_as), do: known_as

  @doc "The same for a box of a map."
  def label_lines(%{label: "" <> label}, known_as), do: [label, "(#{known_as})"]
  def label_lines(_row, known_as), do: [known_as]

  @doc "What opens a process: its registered name, or its pid as its own node writes it."
  def ref(row), do: row.registered_name || local_pid(row.pid)

  ## Around a process

  # Those that put_around/3 names.
  defp targets(rows, relations, max \\ @max_read) do
    for row <- rows,
        relation <- relations,
        ref <- row |> refs(relation) |> Enum.take(max),
        relation == :supervisor or pid?(ref) or String.starts_with?(ref, "{"),
        do: target(ref, row.node)
  end

  # Where to read what `node` writes as `ref`: a process monitored by its name has its node.
  defp target(ref, node) do
    case Regex.run(~r/^\{(.+), :"?([^ "]+@[^ "]+)"?\}$/, ref, capture: :all_but_first) do
      [name, other] -> {other, name}
      nil -> {node, ref}
    end
  end

  # Puts in each row, as `around`, the groups of processes related to it: how,
  # what they're called, and how many are. Those that couldn't be read, and those
  # past the ones shown, are groups without a name. `members` has each of them on
  # its own, and `more` how many others there are for each relation.
  defp put_around(rows, relations, found, max \\ @max_read) do
    for row <- rows, do: Map.merge(row, around(row, relations -- [:supervisor], found, max))
  end

  # Each of its members apart, and how many weren't read.
  defp put_drawn(row) do
    more = for {relation, count} <- row.more, do: more([relation], count)
    Map.put(row, :drawn, Enum.map(row.members, &group([&1])) ++ more)
  end

  defp refs(row, relation),
    do: row |> Map.fetch!(relation) |> List.wrap() |> Enum.uniq() |> List.delete(":undefined")

  # A process related in several ways is in one group with all of them.
  defp around(row, relations, found, max) do
    supervisor = supervisor(row, found)

    first =
      for relation <- relations,
          ref <- Enum.take(refs(row, relation), max),
          do: {ref, relation}

    members =
      first
      |> Enum.group_by(fn {ref, _relation} -> known_as(target(ref, row.node), found) end)
      |> Enum.flat_map(fn {_known_as, [{ref, _relation} | _] = refs} ->
        relations = refs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
        related(ref, relations, row, supervisor, found)
      end)

    unread =
      for relation <- relations,
          count = length(refs(row, relation)) - max,
          count > 0,
          do: {relation(relation, supervisor?(row)), count}

    supervised_by = supervised_by(supervisor, row)
    named = members |> Enum.group_by(& &1.relations) |> Enum.flat_map(&shown/1)
    more = for {relation, count} <- unread, do: more([relation], count)

    %{
      around: Enum.map(supervised_by, &group([&1])) ++ named ++ more,
      members: supervised_by ++ Enum.sort_by(members, & &1.label),
      more: Map.new(unread)
    }
  end

  defp supervised_by(nil, _row), do: []

  defp supervised_by(supervisor, row),
    do: [supervisor |> process(row) |> Map.put(:relations, [:supervised_by])]

  # The names that most have, and how many have another.
  defp shown({relations, members}) do
    {shown, others} =
      members
      |> Enum.group_by(&{&1.kind, &1.name})
      |> Enum.map(fn {_known_by, members} -> group(members) end)
      |> Enum.sort_by(&{-&1.count, &1.name})
      |> Enum.split(@max_names)

    case Enum.sum_by(others, & &1.count) do
      0 -> shown
      count -> shown ++ [more(relations, count)]
    end
  end

  # With its `only` member when it has one.
  defp group([%{relations: relations, kind: kind, name: name} = first | others] = members) do
    only = if others == [], do: first
    %{relations: relations, kind: kind, name: name, count: length(members), only: only}
  end

  defp more(relations, count),
    do: %{relations: relations, kind: :more, name: nil, count: count, only: nil}

  # Its parent, which is only the process that started it unless it's a supervisor.
  defp supervisor(row, found) do
    with [ref] <- refs(row, :supervisor),
         {:ok, parent} <- found[{row.node, ref}],
         true <- supervisor?(parent),
         do: parent,
         else: (_ -> nil)
  end

  defp supervisor?(row), do: String.starts_with?(row.initial_call || "", ":supervisor.")

  # The same for a process's pid and its name.
  defp known_as(target, found) do
    case found[target] do
      {:ok, process} -> {process.node, local_pid(process.pid)}
      _not_a_process_or_unread -> target
    end
  end

  # One of those around `row`, unless it has exited since.
  defp related(ref, relations, row, supervisor, found) do
    case found[target(ref, row.node)] do
      {:ok, process}
      when supervisor != nil and process.pid == supervisor.pid and process.node == supervisor.node ->
        []

      {:ok, process} ->
        relations = Enum.map(relations, &relation(&1, child?(process, row)))
        [process |> process(row) |> Map.put(:relations, relations)]

      {:error, :not_running} ->
        []

      _not_a_pid_or_unread ->
        relations = Enum.map(relations, &relation(&1, false))
        [ref |> member(row, found) |> Map.put(:relations, relations)]
    end
  end

  # What `ref` names, as the node of `row` writes it: the `kind` and `name` that a map
  # groups it by, its `id` when that's all that tells it from others, and where it opens.
  defp member(ref, %{node: node} = row, found) do
    case found[target(ref, node)] do
      {:ok, process} -> process(process, row)
      _not_a_pid_or_unread -> unread(ref, node, found[{:node_of, node, ref}])
    end
  end

  # A map groups the unnamed by what they run, since their labels can each have an ID.
  defp process(process, row) do
    name = process.registered_name || runs(process.initial_call)

    Map.merge(text(process, row), %{
      kind: kind(process),
      name: from(name, process, row),
      id: if(kind(process) == :unnamed, do: local_pid(process.pid)),
      open: {:process, ref(process)},
      node: process.node
    })
  end

  defp text(%{label: "" <> _} = process, row) do
    [label, known_as] = name_lines(process)
    lines = [label, from(known_as, process, row)]
    %{label: Enum.join(lines, " "), lines: lines}
  end

  defp text(%{registered_name: nil} = process, row),
    do: %{label: from("#{name(process)} #{local_pid(process.pid)}", process, row)}

  defp text(process, row), do: %{label: from(name(process), process, row)}

  defp unread("#PID<0." <> _ = pid, node, _node_of),
    do: %{kind: :unread, name: nil, id: pid, label: pid, open: {:process, pid}, node: node}

  defp unread("#PID<" <> _ = pid, node, nil),
    do: %{kind: :unread, name: nil, id: pid, label: pid, open: nil, node: node}

  defp unread("#PID<" <> _ = pid, _node, other) do
    label = "#{local_pid(pid)} on #{other}"
    %{kind: :unread, name: nil, id: label, label: label, open: nil, node: other}
  end

  defp unread("#Port<" <> _ = port, node, _node_of),
    do: %{kind: :port, name: "port", id: port, label: port, open: {:port, port}, node: node}

  # A name, or what isn't a process, such as a socket's reference. It isn't known to open: on
  # a node with an earlier phantom_mcp, a name can be a port's.
  defp unread(ref, node, _node_of) do
    {on, name} = target(ref, node)
    label = if on == node, do: name, else: "#{name} on #{on}"
    %{kind: :named, name: label, id: nil, label: label, open: nil, node: on}
  end

  defp relation(:links, true), do: :supervises
  defp relation(:links, false), do: :linked
  defp relation(relation, _child?), do: relation

  defp child?(process, row),
    do: supervisor?(row) and process.supervisor in [row.pid, row.registered_name]

  defp kind(%{registered_name: nil}), do: :unnamed
  defp kind(_process), do: :named

  # With the node of one that's on another than `row` is.
  defp from(text, %{node: node}, %{node: node}), do: text
  defp from(text, process, _row), do: "#{text} on #{process.node}"

  ## Reading

  defp read(targets, opts) do
    nodes = Map.new([node() | Node.list()], &{to_string(&1), &1})
    timeout = opts[:timeout] || @timeout
    deadline = System.monotonic_time(:millisecond) + timeout
    opts = [timeout: timeout, max_bytes: @max_bytes]

    targets
    |> Enum.uniq()
    |> Enum.map(fn {node, ref} = target -> {target, request(nodes[node], ref, opts)} end)
    |> Map.new(fn {target, request} -> {target, receive_row(request, deadline)} end)
  end

  defp request(nil, _ref, _opts), do: nil

  defp request(node, ref, opts),
    do: :erpc.send_request(node, Runtime, :process, [%{"process" => lookup(ref)}, opts])

  # Which node a pid that couldn't be read is on, when it's another one than the node that
  # wrote it: only that one can tell, from a number that's its own.
  defp nodes_of_unread(found, opts) do
    nodes = Map.new([node() | Node.list()], &{to_string(&1), &1})
    deadline = System.monotonic_time(:millisecond) + (opts[:timeout] || @timeout)

    requests =
      for {{node, "#PID" <> pid = ref}, {:error, _why}} <- found,
          not String.starts_with?(pid, "<0."),
          is_map_key(nodes, node) do
        args = [String.to_charlist(pid)]
        {{:node_of, node, ref}, :erpc.send_request(nodes[node], :erlang, :list_to_pid, args)}
      end

    Map.new(requests, fn {key, request} -> {key, receive_node(request, deadline)} end)
  end

  defp receive_node(request, deadline) do
    request |> :erpc.receive_response({:abs, deadline}) |> node() |> to_string()
  catch
    _kind, _reason -> nil
  end

  # The runtime takes a name without the quotes that some are written with.
  defp lookup(~s(:") <> name), do: name |> String.trim_trailing(~s(")) |> Macro.unescape_string()
  defp lookup(ref), do: ref

  defp receive_row(nil, _deadline), do: {:error, "not connected"}

  defp receive_row(request, deadline) do
    case :erpc.receive_response(request, {:abs, deadline}) do
      {:ok, %{rows: [row]}} -> {:ok, row}
      {:ok, %{rows: []}} -> {:error, :too_large}
      {:error, "No process" <> _} -> {:error, :not_running}
      {:error, message} -> {:error, message}
    end
  catch
    :error, {:erpc, reason} -> {:error, to_string(reason)}
    :error, {:exception, reason, _stacktrace} -> {:error, Exception.format_banner(:error, reason)}
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end
end
