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

  import Phantom.Dashboard.Components, only: [sort_rows: 3]

  import Phantom.Dashboard.HistoryReader,
    only: [check_sorts: 2, cut: 1, given: 1, start_of_id: 1]

  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Router

  @answers %{
    "timeout" => "Timed out",
    "tls_error" => "TLS error",
    "connection_refused" => "No connection"
  }

  # `busiest_agent` is the order of the requests that no column has.
  @columns %{
    requests: ~w[busiest_agent agent method requests failed p50 p95 p99],
    webhooks: ~w[host updates delivered lost gave_up dropped retries last_delivered_at],
    failures: ~w[at host task update answer outcome]
  }

  @doc """
  The requests, webhooks and failed pushes of the node picked, or of `"all"`, and the
  names of its routers when none of them has agents. Each is sorted as `sorts` says.
  """
  def read(%{"nodes" => [picked], "sorts" => sorts}, opts) do
    with :ok <- check_sorts(sorts, @columns), do: read(picked, sorts, opts)
  end

  defp read(picked, sorts, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    each = fn key -> Enum.flat_map(answers, fn {_node, answer} -> answer[key] end) end
    updates = updates(each.(:pushes))

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       sorts: sorts,
       requests: each.(:requests) |> requests() |> sort_requests(sorts.requests),
       webhooks: updates |> webhooks() |> sort_rows(sorts.webhooks, value(sorts.webhooks)),
       failures:
         updates |> failures() |> sort_rows(sorts.failures, failure_value(sorts.failures)),
       without_agents: without_agents(each.(:routers)),
       histories: HistoryReader.histories(answers)
     }}
  end

  defp sort_requests(rows, {"busiest_agent", _direction}), do: rows
  defp sort_requests(rows, sort), do: sort_rows(rows, sort, value(sort))

  defp value({"agent", _direction}), do: &given(&1.agent)
  defp value({"method", _direction}), do: & &1.method
  defp value({"requests", _direction}), do: & &1.requests
  defp value({"failed", _direction}), do: & &1.error_rate
  defp value({"p50", _direction}), do: & &1.p50
  defp value({"p95", _direction}), do: & &1.p95
  defp value({"p99", _direction}), do: & &1.p99
  defp value({"host", _direction}), do: & &1.host
  defp value({"updates", _direction}), do: & &1.updates
  defp value({"delivered", _direction}), do: & &1.delivered
  defp value({"lost", _direction}), do: & &1.lost
  defp value({"gave_up", _direction}), do: & &1.gave_up
  defp value({"dropped", _direction}), do: & &1.dropped
  defp value({"retries", _direction}), do: & &1.retries
  defp value({"last_delivered_at", _direction}), do: & &1.last_delivered_at

  defp failure_value({"at", _direction}), do: & &1.at
  defp failure_value({"host", _direction}), do: & &1.host
  defp failure_value({"task", _direction}), do: &given(&1.task)
  defp failure_value({"update", _direction}), do: & &1.update
  # A status is before the ones that are text, as numbers are.
  defp failure_value({"answer", _direction}), do: &answer/1
  # The states are in the order of the page's words for them, and then by try.
  defp failure_value({"outcome", _direction}),
    do: &{&1.state, &1.attempt || 0, &1.retries_left || 0}

  @doc "What a webhook answered: an HTTP status, or why there's none, or nil."
  def answer(%{error_code: nil, error_class: class}), do: @answers[class] || class
  def answer(%{error_code: code}), do: code

  @doc "Whether it's the name of an error, and not in words."
  def named_error?(%{error_code: code, error_class: class}),
    do: code == nil and class != nil and not is_map_key(@answers, class)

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
      gave_up = Map.get(states, :gave_up, 0)
      dropped = Map.get(states, :dropped, 0)

      %{
        host: host,
        updates: length(updates),
        delivered: Map.get(states, :delivered, 0),
        lost: gave_up + dropped,
        gave_up: gave_up,
        dropped: dropped,
        retries: updates |> Enum.concat() |> Enum.count(&retry?/1),
        last_delivered_at:
          for([%{outcome: :ok, at: at} | _] <- updates, do: at) |> Enum.max(fn -> nil end)
      }
    end)
    |> Enum.sort_by(&{-&1.lost, -&1.updates, &1.host})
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
