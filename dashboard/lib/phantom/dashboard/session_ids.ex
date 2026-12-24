defmodule Phantom.Dashboard.SessionIds do
  @moduledoc false
  # Hides a session's ID, which lets whoever has it act as that client, where it's a trace's
  # or a span's too. A client can choose all of them, so they can be the same.

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.SessionMeta
  alias Phantom.Tracker

  @ids [:trace_id, :span_id, :parent_span_id]

  # A node that doesn't answer mustn't hold up a page that shows another's calls.
  @timeout to_timeout(second: 1)

  @doc "These calls, with only the end of each ID that's a session's on any node that answers."
  def hide(calls, opts) do
    ids = for call <- calls, key <- @ids, id = call[key], uniq: true, do: lower(id)
    known = known(ids, opts)

    for call <- calls do
      Map.new(call, fn {key, value} ->
        {key,
         if((key in @ids and value) && lower(value) in known, do: hidden(value), else: value)}
      end)
    end
  end

  defp hidden(id), do: "…" <> HistoryReader.end_of_id(id)

  defp known([], _opts), do: []

  defp known(ids, opts) do
    timeout = min(Keyword.get(opts, :timeout, @timeout), @timeout)
    {answers, _errors} = HistoryReader.read("all", __MODULE__, [ids], timeout: timeout)
    for {_node, known} <- answers, id <- known, uniq: true, do: id
  end

  @doc false
  # Called on each node.
  def on_node(ids) do
    recorded = Enum.map(History.list() ++ History.list(kind: :request), & &1[:session_id])
    live = for {id, _meta} <- SessionMeta.list() ++ Tracker.list_sessions(), do: id
    sessions = for id <- recorded ++ live, id, into: MapSet.new(), do: lower(id)
    Enum.filter(ids, &(&1 in sessions))
  end

  # A trace's ID can be written in capitals or not, so one in the other case is hidden too.
  defp lower(id), do: String.downcase(id, :ascii)
end
