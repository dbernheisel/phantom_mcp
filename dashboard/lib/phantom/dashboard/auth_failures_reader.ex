defmodule Phantom.Dashboard.AuthFailuresReader do
  @moduledoc false
  # Reads the requests turned away in each node's history for the Auth failures page. A node
  # where the application didn't turn that on says nothing of what it has.

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Dashboard.HistoryReader

  @doc """
  The requests turned away on the node picked, or on `"all"`: the latest first, and counted by
  reason and answer. Nothing is read while the page is off here, whatever other nodes have.
  """
  def read(%{"nodes" => [picked]}, opts) do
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
       reasons: reasons(recent),
       recent: recent,
       histories: HistoryReader.histories(answers)
     }}
  end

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
