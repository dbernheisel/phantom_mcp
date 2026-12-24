defmodule Phantom.Dashboard.A2AReader do
  @moduledoc false
  # Reads the A2A requests and pushes in each node's history for the A2A page.
  #
  # The history has an entry for each try to deliver an update. Phantom delivers a task's
  # updates one at a time, from the node that made them. An application that delivers them
  # from jobs can try several at once, and each try on another node, so the tries are put
  # together here and not on each node.
  #
  # The history can't say that a router has no agents, so the routers themselves do.

  import Phantom.Dashboard.HistoryReader, only: [cut: 1, given: 1, start_of_id: 1]

  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Router

  @doc """
  The requests, webhooks and failed pushes of the node picked, or of `"all"`, and the
  names of its routers when none of them has agents.
  """
  def read(%{"nodes" => [picked]}, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    each = fn key -> Enum.flat_map(answers, fn {_node, answer} -> answer[key] end) end
    updates = updates(each.(:pushes))

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       requests: requests(each.(:requests)),
       webhooks: webhooks(updates),
       failures: failures(updates),
       without_agents: without_agents(each.(:routers)),
       histories: HistoryReader.histories(answers)
     }}
  end

  defp without_agents(routers) do
    if Enum.any?(routers, fn {_name, agents?} -> agents? end),
      do: [],
      else: routers |> Enum.map(fn {name, _agents?} -> name end) |> Enum.uniq() |> Enum.sort()
  end

  defp requests(rows) do
    rows = rows |> Enum.group_by(&{&1.agent, &1.method}) |> Enum.map(&add_up_requests/1)
    of_agent = Enum.group_by(rows, & &1.agent, & &1.requests)

    Enum.sort_by(rows, fn row ->
      {-Enum.sum(of_agent[row.agent]), row.agent, -row.requests, row.method}
    end)
  end

  defp add_up_requests({{agent, method}, rows}) do
    outcomes = rows |> Enum.map(& &1.outcomes) |> Enum.reduce(&add/2)
    durations = rows |> Enum.flat_map(& &1.durations) |> Enum.sort()

    %{
      agent: agent,
      method: method,
      requests: outcomes |> Map.values() |> Enum.sum(),
      error_rate: HistoryReader.error_rate(outcomes),
      p50: HistoryReader.percentile(durations, 50),
      p95: HistoryReader.percentile(durations, 95),
      p99: HistoryReader.percentile(durations, 99)
    }
  end

  defp add(one, other), do: Map.merge(one, other, fn _key, a, b -> a + b end)

  ## The tries of the pushes, from every node

  # Each update's tries, the last one first. A dropped one has none.
  defp updates(pushes) do
    {dropped, tries} = Enum.split_with(pushes, &(&1.outcome == :dropped))

    tries
    |> Enum.sort_by(& &1.at)
    |> Enum.group_by(&{&1.host, &1.task_id, &1.config_id, &1.update})
    |> Enum.flat_map(fn {_webhook, tries} ->
      {open, ended} = Enum.reduce(tries, {[], []}, &put_try/2)
      open ++ ended
    end)
    |> Enum.concat(Enum.map(dropped, &[&1]))
  end

  # The history doesn't say which update a try is of. It's put with the newest one that
  # waits for it, and the counts are the same if that was another one's.
  defp put_try(try, {open, ended}) do
    {earlier, open} = pop_earlier(try, open)
    update = [try | earlier]
    if ended?(try), do: {open, [update | ended]}, else: {[update | open], ended}
  end

  defp pop_earlier(%{attempt: attempt}, open) do
    earlier =
      for {[last | _], index} <- Enum.with_index(open),
          is_integer(attempt) and last.attempt < attempt,
          do: {attempt - last.attempt, index}

    case earlier do
      [] -> {[], open}
      earlier -> List.pop_at(open, earlier |> Enum.min() |> elem(1))
    end
  end

  # Without its number, a try can't be put with another.
  defp ended?(try), do: try.outcome == :ok or try.attempt == nil or try.retries_left == 0

  defp webhooks(updates) do
    updates
    |> Enum.group_by(fn [last | _] -> last.host end)
    |> Enum.map(fn {host, updates} ->
      states = Enum.frequencies_by(updates, &state/1)

      %{
        host: host,
        updates: length(updates),
        delivered: Map.get(states, :delivered, 0),
        gave_up: Map.get(states, :gave_up, 0),
        dropped: Map.get(states, :dropped, 0),
        retries: updates |> Enum.concat() |> Enum.count(&retry?/1),
        last_delivered_at:
          for([%{outcome: :ok, at: at} | _] <- updates, do: at) |> Enum.max(fn -> nil end)
      }
    end)
    |> Enum.sort_by(&{-(&1.gave_up + &1.dropped), -&1.updates, &1.host})
  end

  defp state([%{outcome: :ok} | _]), do: :delivered
  defp state([%{outcome: :dropped} | _]), do: :dropped
  defp state([%{retries_left: 0} | _]), do: :gave_up
  defp state(_may_be_tried_again), do: :failed

  defp retry?(try), do: is_integer(try.attempt) and try.attempt > 1

  defp failures(updates) do
    updates
    |> Enum.filter(&failed?/1)
    |> Enum.map(&failure/1)
    |> Enum.sort_by(& &1.at, :desc)
  end

  # A dropped update was never tried, so it's only counted.
  defp failed?([last | _] = tries) do
    case state(tries) do
      :delivered -> retry?(last)
      :dropped -> false
      _failed -> true
    end
  end

  defp failure([last | _] = tries) do
    failed = Enum.find(tries, &(&1.outcome != :ok))

    %{
      at: last.at,
      host: last.host,
      task: start_of_id(last.task_id),
      update: last.update,
      state: state(tries),
      attempt: last.attempt,
      retries_left: last.retries_left,
      error_code: failed[:error_code],
      error_class: failed[:error_class]
    }
  end

  ## On each node

  @doc false
  def on_node do
    {entries, history} = HistoryReader.entries()

    %{
      requests: entries |> Enum.filter(&is_map_key(&1, :agent_id)) |> count_requests(),
      pushes: for(entry <- Enum.reverse(entries), push?(entry), do: push(entry)),
      routers:
        for({router, agents?} <- Router.A2A.loaded_routers(), do: {inspect(router), agents?}),
      history: history
    }
  end

  # A client can name any method, so an entry of a request can have this one too.
  defp push?(entry), do: entry.method == "a2a/push" and is_map_key(entry, :config_id)

  defp count_requests(entries) do
    entries
    |> Enum.group_by(&{cut(&1.agent_id), cut(&1.method)})
    |> Enum.map(fn {{agent, method}, entries} ->
      %{
        agent: agent,
        method: method,
        outcomes: Enum.frequencies_by(entries, & &1.outcome),
        durations: Enum.map(entries, & &1.duration_us)
      }
    end)
  end

  defp push(entry) do
    %{
      at: entry.at,
      host: entry.name |> given() |> cut(),
      task_id: entry.task_id,
      config_id: entry.config_id,
      update: entry[:update],
      attempt: entry[:attempt],
      retries_left: entry[:retries_left],
      outcome: entry.outcome,
      error_code: entry[:error_code],
      error_class: entry[:error_class]
    }
  end
end
