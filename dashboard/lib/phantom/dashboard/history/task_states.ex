defmodule Phantom.Dashboard.History.TaskStates do
  @moduledoc false
  # The states that were sent of one task, as `{sent_at, status}`, the last sent first.
  #
  # A state can be recorded after a newer one, and another node can send one in between. So
  # when the last state began is worked out from the list, not kept as it changes.

  @max 30

  @doc "Add a state in its place by time."
  def add(states, {at, _status} = sent) do
    {newer, older} = Enum.split_while(states, fn {sent_at, _status} -> sent_at > at end)
    thin(newer ++ [sent | older])
  end

  @doc "The states that several nodes sent of one task."
  def merge(lists),
    do: lists |> Enum.concat() |> Enum.sort_by(fn {at, _status} -> at end, :desc)

  @doc "When the last state was first sent, since another one was."
  def since([{at, status} | states]) do
    Enum.reduce_while(states, at, fn
      {earlier, ^status}, _at -> {:cont, earlier}
      _other, at -> {:halt, at}
    end)
  end

  defp thin(states) when length(states) <= @max, do: states

  # A client can poll for hours. One that's told the same before and after can go, the one
  # that leaves the smallest gap for its age first. So a state that another node sent, or
  # that's recorded late, still has a poll soon after it.
  defp thin([{last, _status} | _] = states) do
    gaps =
      for {[{after_at, status}, {at, status}, {before_at, status}], index} <-
            states |> Enum.chunk_every(3, 1, :discard) |> Enum.with_index(1),
          do: {(after_at - before_at) / max(last - at, 1), index}

    case gaps do
      [] -> Enum.drop(states, -1)
      gaps -> List.delete_at(states, gaps |> Enum.min() |> elem(1))
    end
  end
end
