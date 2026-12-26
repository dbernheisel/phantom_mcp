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
  # are shown of those around it in the same way.
  @max_read 50
  @max_names 8

  @doc """
  One process on each node, or an unnamed one on its own, and what's around it
  on the node picked. With all nodes picked, that's where it has the most
  messages waiting.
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

    drawn =
      rows
      |> drawn(picked, nodes)
      |> put_around([:supervisor, :monitored_by, :links, :monitors], opts)

    {:ok,
     %{
       rows: rows,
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
  The label of the processes that run a LiveView, as `Phantom.Tools.Runtime` masks it.

      iex> Phantom.Dashboard.ProcessReader.live_view_label("MyAppWeb.OrderLive")
      "{Phoenix.LiveView, MyAppWeb.OrderLive, *}"
  """
  def live_view_label(live_view), do: "{Phoenix.LiveView, #{live_view}, *}"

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

      {:ok, %{result | rows: put_around(rows, [:monitored_by], opts), notes: notes}}
    end
  end

  defp monitored_by({:ok, row}), do: row.monitored_by
  defp monitored_by({:error, _why}), do: []

  @doc "Puts the name of each row's owner in it, as `owner_name`."
  def put_owner_names(rows, opts) do
    found = read(Enum.map(rows, &owner/1), opts)

    for row <- rows do
      {_node, pid} = owner = owner(row)

      case found[owner] do
        {:ok, process} -> Map.put(row, :owner_name, name(process))
        {:error, _why} -> Map.put(row, :owner_name, pid)
      end
    end
  end

  defp owner(row), do: {row.node, local_pid(row.owner)}

  @doc """
  A pid as its own node writes it, for the pid of a process on another node.

      iex> Phantom.Dashboard.ProcessReader.local_pid("#PID<21234.598.0>")
      "#PID<0.598.0>"
  """
  def local_pid(pid), do: String.replace(pid, ~r/^#PID<\d+\./, "#PID<0.")

  @doc """
  What to call a process: its registered name, or what it runs.

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: "MyApp.Pricing", initial_call: nil})
      "MyApp.Pricing"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: "MyAppWeb.OrderLive.mount/3"})
      "MyAppWeb.OrderLive"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: ~s(:supervisor."Elixir.MyApp.Uploads"/1)})
      "MyApp.Uploads"

      iex> Phantom.Dashboard.ProcessReader.name(%{registered_name: nil, initial_call: ":erlang.apply/2"})
      ":erlang.apply/2"
  """
  def name(%{registered_name: nil, initial_call: call}) do
    call
    |> String.replace(~r/^:supervisor\.("Elixir\.)?(.+?)"?\/1$/, "\\2")
    |> String.replace(~r/\.(init|mount)\/\d$/, "")
  end

  def name(%{registered_name: name}), do: name

  ## Around a process

  # Puts in each row, as `around`, the groups of processes related to it: how,
  # what they're called, and how many are. Those that couldn't be read, and those
  # past the ones shown, are groups without a name.
  defp put_around(rows, relations, opts) do
    found =
      read(
        for(
          row <- rows,
          relation <- relations,
          ref <- row |> refs(relation) |> Enum.take(@max_read),
          relation == :supervisor or pid?(ref),
          do: {row.node, ref}
        ),
        opts
      )

    for row <- rows, do: Map.put(row, :around, around(row, relations -- [:supervisor], found))
  end

  defp refs(row, relation),
    do: row |> Map.fetch!(relation) |> List.wrap() |> Enum.uniq() |> List.delete(":undefined")

  # A process related in several ways is in one group with all of them.
  defp around(row, relations, found) do
    supervisor = supervisor(row, found)

    first =
      for relation <- relations,
          ref <- Enum.take(refs(row, relation), @max_read),
          do: {ref, relation}

    named =
      first
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.flat_map(fn {ref, relations} -> related(ref, relations, row, supervisor, found) end)
      |> Enum.frequencies()
      |> Enum.group_by(fn {{relations, _kind, _name}, _count} -> relations end)
      |> Enum.flat_map(&shown/1)

    unread =
      for relation <- relations,
          count = length(refs(row, relation)) - @max_read,
          count > 0,
          do: more([relation(relation, supervisor?(row))], count)

    supervised_by(supervisor) ++ named ++ unread
  end

  defp supervised_by(nil), do: []

  defp supervised_by(supervisor),
    do: [%{relations: [:supervised_by], kind: :named, name: name(supervisor), count: 1}]

  # The names that most have, and how many have another.
  defp shown({relations, groups}) do
    {shown, others} =
      groups
      |> Enum.sort_by(fn {{_relations, _kind, name}, count} -> {-count, name} end)
      |> Enum.split(@max_names)

    shown =
      for {{relations, kind, name}, count} <- shown,
          do: %{relations: relations, kind: kind, name: name, count: count}

    case Enum.sum_by(others, &elem(&1, 1)) do
      0 -> shown
      count -> shown ++ [more(relations, count)]
    end
  end

  defp more(relations, count), do: %{relations: relations, kind: :more, name: nil, count: count}

  # Its parent, which is only the process that started it unless it's a supervisor.
  defp supervisor(row, found) do
    with [ref] <- refs(row, :supervisor),
         {:ok, parent} <- found[{row.node, ref}],
         true <- supervisor?(parent),
         do: parent,
         else: (_ -> nil)
  end

  defp supervisor?(row), do: String.starts_with?(row.initial_call || "", ":supervisor.")

  # What a group is known by, for one of those around `row`.
  defp related("#PID<" <> _ = ref, relations, row, supervisor, found) do
    case found[{row.node, ref}] do
      {:ok, %{pid: pid}} when supervisor != nil and pid == supervisor.pid ->
        []

      {:ok, process} ->
        relations = Enum.map(relations, &relation(&1, child?(process, row)))
        [{relations, kind(process), name_from(process, row)}]

      {:error, :not_running} ->
        []

      {:error, _why} ->
        [{Enum.map(relations, &relation(&1, false)), :unread, nil}]
    end
  end

  defp related("#Port<" <> _, relations, _row, _supervisor, _found),
    do: [{Enum.map(relations, &relation(&1, false)), :port, "port"}]

  # Monitored by its name.
  defp related(ref, relations, _row, _supervisor, _found), do: [{relations, :named, ref}]

  defp relation(:links, true), do: :supervises
  defp relation(:links, false), do: :linked
  defp relation(relation, _child?), do: relation

  defp child?(process, row),
    do: supervisor?(row) and process.supervisor in [row.pid, row.registered_name]

  defp kind(%{registered_name: nil}), do: :unnamed
  defp kind(_process), do: :named

  defp name_from(%{node: node} = process, %{node: node}), do: name(process)
  defp name_from(process, _row), do: "#{name(process)} on #{process.node}"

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
