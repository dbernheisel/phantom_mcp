defmodule Phantom.Dashboard.SessionReader do
  @moduledoc false
  # Reads the live sessions for the Sessions page, and who calls for the Clients page.
  #
  # A session is live while Phantom answers it: until its client ends it, or a day after
  # its last request. The history has calls but not sessions, so those and their streams
  # are Phantom's own lists. Each node has a copy, so one that restarted lacks some.

  import Phantom.Dashboard.HistoryReader, only: [client: 2, cut: 1, given: 1]

  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Request
  alias Phantom.SessionMeta
  alias Phantom.Tracker

  @rows_per_page 100

  @doc """
  A page of the live sessions of the node picked, or of `"all"`: each is on the node that
  has its stream, or that took its last call. With `"all"`, there are also those on none.
  """
  def sessions(%{"nodes" => [picked], "page" => page}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    histories = HistoryReader.histories(answers)

    live =
      answers
      |> live(picked)
      |> Enum.sort_by(&{is_nil(&1.node), &1.node, -(&1.last_at || 0), &1.session_id})

    every_node? = errors == [] and (picked == "all" or Node.list() == [])

    {:ok,
     live
     |> page(page)
     |> Map.update!(:rows, fn rows -> Enum.map(rows, &session/1) end)
     |> Map.merge(%{
       picked: picked,
       notes: [],
       errors: errors,
       histories: histories,
       streams: Enum.count(live, & &1.stream?),
       nodes: Enum.reduce(live, %{}, &count_on_node/2),
       # A node that wasn't read can have calls of a session that these don't.
       complete_since: if(every_node?, do: HistoryReader.complete_since(histories))
     })}
  end

  @doc """
  A page of the clients of the node picked, or of `"all"`, by name, version and protocol
  version: those that called, and those with a live session.
  """
  def clients(%{"nodes" => [picked], "page" => page}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    histories = HistoryReader.histories(answers)

    clients =
      answers
      |> Enum.flat_map(fn {_node, answer} -> answer.clients end)
      |> Enum.concat(answers |> live(picked) |> Enum.map(&without_calls/1))
      |> Enum.group_by(& &1.id)
      |> Enum.map(fn {_client, same} -> same |> Enum.reduce(&merge_clients/2) |> summarize() end)
      |> Enum.sort_by(&{-&1.calls, -&1.live, is_nil(&1.name), &1.name, &1.version, &1.protocol})

    {:ok,
     clients
     |> page(page)
     |> Map.merge(%{
       picked: picked,
       notes: [],
       errors: errors,
       histories: histories,
       calls: clients |> Enum.map(& &1.calls) |> Enum.sum(),
       protocols: protocols(clients),
       complete_since: HistoryReader.complete_since(histories)
     })}
  end

  # A read can have fewer rows than the one before.
  defp page(all, page) do
    total = length(all)
    page = min(page, max(1, ceil(total / @rows_per_page)))
    before = (page - 1) * @rows_per_page

    %{
      rows: Enum.slice(all, before, @rows_per_page),
      total: total,
      page: page,
      before: before
    }
  end

  ## Sessions

  defp live(answers, picked) do
    streams =
      for {_node, %{streams: streams}} <- answers, stream <- streams, into: %{}, do: stream

    called =
      answers
      |> Enum.flat_map(fn {node, answer} ->
        for {id, calls} <- answer.called, do: {id, Map.put(calls, :node, node)}
      end)
      |> Enum.group_by(fn {id, _calls} -> id end, fn {_id, calls} -> calls end)

    answers
    |> Enum.flat_map(fn {_node, answer} -> answer.live end)
    |> Enum.uniq_by(& &1.session_id)
    |> Enum.map(&place(&1, streams[&1.session_id], Map.get(called, &1.session_id, [])))
    |> Enum.filter(&(picked in ["all", &1.node]))
  end

  defp place(session, stream_node, called) do
    last = Enum.max_by(called, & &1.last_at, fn -> %{node: nil, last_at: nil} end)

    Map.merge(session, %{
      node: stream_node || last.node,
      stream?: stream_node != nil,
      last_at: last.last_at,
      calls: called |> Enum.map(& &1.calls) |> Enum.sum()
    })
  end

  defp count_on_node(session, nodes) do
    streams = if session.stream?, do: 1, else: 0

    Map.update(nodes, session.node, {1, streams}, fn {sessions, open} ->
      {sessions + 1, open + streams}
    end)
  end

  defp session(live) do
    %{
      id: HistoryReader.end_of_id(live.session_id),
      node: live.node,
      client: client(live.client.name, live.client.version),
      started_at: started_at(live.session_id),
      last_at: live.last_at,
      stream?: live.stream?,
      calls: live.calls
    }
  end

  @doc """
  When a session started, from its ID: Phantom's are UUIDv7, which start with the time in
  milliseconds. Nil for one that a client made.
  """
  def started_at(
        <<a::binary-8, "-", b::binary-4, "-", c::binary-4, "-", d::binary-4, "-", e::binary-12>>
      ) do
    case Base.decode16(a <> b <> c <> d <> e, case: :mixed) do
      {:ok, <<milliseconds::48, 7::4, _random_a::12, 2::2, _random_b::62>>} ->
        milliseconds * 1_000

      _another ->
        nil
    end
  end

  def started_at(_made_by_client), do: nil

  ## Clients

  defp without_calls(%{client: client}),
    do: Map.merge(client, %{live: 1, outcomes: %{}, last_at: nil})

  defp merge_clients(one, other) do
    %{
      one
      | live: one.live + other.live,
        outcomes: Map.merge(one.outcomes, other.outcomes, fn _outcome, a, b -> a + b end),
        last_at: latest(one.last_at, other.last_at)
    }
  end

  defp latest(nil, at), do: at
  defp latest(at, nil), do: at
  defp latest(one, other), do: max(one, other)

  defp summarize(client) do
    client
    |> Map.drop([:id, :outcomes])
    |> Map.merge(%{
      keeps_sessions?: not Request.modern?(client.protocol),
      calls: client.outcomes |> Map.values() |> Enum.sum(),
      error_rate: HistoryReader.error_rate(client.outcomes)
    })
  end

  defp protocols(clients) do
    clients
    |> Enum.group_by(& &1.protocol, & &1.calls)
    |> Enum.map(fn {protocol, calls} -> {protocol, Enum.sum(calls)} end)
    |> Enum.reject(fn {_protocol, calls} -> calls == 0 end)
    |> Enum.sort_by(fn {protocol, calls} -> {-calls, is_nil(protocol), protocol} end)
  end

  ## On each node

  @doc false
  def on_node do
    %{calls: calls, history: history} = HistoryReader.on_node()

    %{
      live: Enum.map(SessionMeta.list(), &live_session/1),
      streams: for({id, %{pid: pid}} <- Tracker.list_sessions(), do: {id, to_string(node(pid))}),
      called: called(calls),
      clients: clients(calls),
      history: history
    }
  end

  defp live_session({id, meta}), do: %{session_id: id, client: client(meta)}

  @doc "Who a live session's client is, from what Phantom keeps of it."
  def client(meta) do
    {name, version} = name_and_version(meta[:client_info])
    identify(name, version, meta[:protocol_version])
  end

  # As telemetry has them, since `initialize` keeps whatever the client sent.
  defp name_and_version(%{"name" => name} = info) when is_binary(name),
    do: {name, if(is_binary(info["version"]), do: info["version"])}

  defp name_and_version(_nameless), do: {nil, nil}

  defp called(calls) do
    calls
    |> Enum.group_by(& &1[:session_id])
    |> Enum.map(fn {id, [last | _] = calls} ->
      {id, %{calls: length(calls), last_at: last.at}}
    end)
  end

  defp clients(calls) do
    calls
    |> Enum.group_by(&{&1[:client_name], &1[:client_version], &1[:protocol_version]})
    |> Enum.map(fn {{name, version, protocol}, [last | _] = calls} ->
      name
      |> identify(version, protocol)
      |> Map.merge(%{
        live: 0,
        outcomes: Enum.frequencies_by(calls, & &1[:outcome]),
        last_at: last.at
      })
    end)
  end

  defp identify(name, version, protocol) do
    # A request can name any version. Phantom agrees only on those it has.
    protocol = if protocol in Request.supported_protocols(), do: protocol
    name = given(name)
    version = name && given(version)

    %{
      # In place of the whole name and version, which can be megabytes.
      id: :crypto.hash(:sha256, :erlang.term_to_binary({name, version, protocol})),
      name: cut(name),
      version: cut(version),
      protocol: protocol
    }
  end
end
