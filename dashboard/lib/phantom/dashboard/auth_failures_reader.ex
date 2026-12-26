defmodule Phantom.Dashboard.AuthFailuresReader do
  @moduledoc false
  # Reads the requests turned away in each node's history for the Auth failures page. A node
  # where the application didn't turn that on says nothing of what it has.

  import Phantom.Dashboard.Components, only: [sort_rows: 3]
  import Phantom.Dashboard.HistoryReader, only: [check_sorts: 2, given: 1]

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Dashboard.HistoryReader

  @reasons %{
    host_not_allowed: "Host not allowed",
    origin_not_allowed: "Origin not allowed",
    request_too_large: "Request too large",
    unauthorized: "Not signed in, or token refused",
    forbidden: "Forbidden",
    rate_limited: "Too many requests"
  }

  @by_phantom [:host_not_allowed, :origin_not_allowed, :request_too_large]
  @by_connect [:unauthorized, :forbidden]

  @columns %{
    reasons: ~w[reason status requests last_at decided_by],
    recent: ~w[at reason path origin node]
  }

  @doc """
  The requests turned away on the node picked, or on `"all"`: each, and counted by reason and
  answer, both sorted as `sorts` says. Nothing is read while the page is off here, whatever
  other nodes have.
  """
  def read(%{"nodes" => [picked], "sorts" => sorts}, opts) do
    with :ok <- check_sorts(sorts, @columns), do: read(picked, sorts, opts)
  end

  defp read(picked, sorts, opts) do
    {answers, errors} =
      if History.auth_failures?(),
        do: HistoryReader.read(picked, __MODULE__, [], opts),
        else: {[], []}

    recent =
      for({node, answer} <- answers, row <- answer.rejections, do: Map.put(row, :node, node))
      |> Enum.sort_by(& &1.at, :desc)

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       on?: History.auth_failures?(),
       sorts: sorts,
       reasons: recent |> reasons() |> sort_rows(sorts.reasons, value(sorts.reasons)),
       recent: sort_rows(recent, sorts.recent, value(sorts.recent)),
       histories: HistoryReader.histories(answers)
     }}
  end

  defp value({"reason", _direction}), do: &(&1.reason && (in_words(&1.reason) || "#{&1.reason}"))
  defp value({"status", _direction}), do: & &1.status
  defp value({"requests", _direction}), do: & &1.requests
  defp value({"last_at", _direction}), do: & &1.last_at
  defp value({"decided_by", _direction}), do: &decided_by(&1.reason)
  defp value({"at", _direction}), do: & &1.at
  defp value({"path", _direction}), do: &given(&1.path)
  defp value({"origin", _direction}), do: &given(&1.origin)
  defp value({"node", _direction}), do: & &1.node

  @doc "What the page says of a reason, or nil for one that an application gives in an event of its own."
  def in_words(reason), do: @reasons[reason]

  @doc "Who turned away a request for this `reason`."
  def decided_by(reason) when reason in @by_phantom, do: "Phantom"
  def decided_by(reason) when reason in @by_connect, do: "Your router's connect/2"
  def decided_by(:rate_limited), do: "Your rate limiter"
  def decided_by(_another), do: "Your application"

  defp reasons(recent) do
    recent
    |> Enum.group_by(&{&1.reason, &1.status})
    |> Enum.map(fn {{reason, status}, [last | _] = all} ->
      %{reason: reason, status: status, requests: length(all), last_at: last.at}
    end)
    |> Enum.sort_by(&{-&1.requests, -&1.last_at})
  end

  @doc false
  def on_node do
    rejections =
      if History.auth_failures?(), do: History.list(kind: :auth_failure), else: []

    %{
      rejections: Enum.map(rejections, &shown/1),
      history: %{
        oldest_at: rejections |> Enum.map(& &1.at) |> Enum.min(fn -> nil end),
        full: length(rejections) >= History.max_entries(),
        recording_since: Capture.recording_since(Capture.rejected())
      }
    }
  end

  # An application can record one with less.
  defp shown(rejection) do
    %{
      at: rejection.at,
      reason: rejection[:reason],
      status: rejection[:status],
      path: text(rejection[:path]),
      origin: text(rejection[:origin])
    }
  end

  # A client can send any bytes, and a page can only show text.
  defp text(nil), do: nil
  defp text(sent), do: sent |> String.replace_invalid() |> HistoryReader.cut()
end
