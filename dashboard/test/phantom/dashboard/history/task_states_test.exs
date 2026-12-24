defmodule Phantom.Dashboard.History.TaskStatesTest do
  use ExUnit.Case, async: true

  alias Phantom.Dashboard.History.TaskStates

  # In the order they were sent. It's working again since 40.
  @sent [{10, :working}, {20, :working}, {30, :input_required}, {40, :working}, {50, :working}]

  defp add_all(sent), do: Enum.reduce(sent, [], &TaskStates.add(&2, &1))

  defp orders([]), do: [[]]
  defp orders(list), do: for(one <- list, rest <- orders(list -- [one]), do: [one | rest])

  test "are the same in whichever order they're recorded" do
    for order <- orders(@sent), do: assert(add_all(order) == Enum.reverse(@sent))
    assert TaskStates.since(add_all(@sent)) == 40
  end

  test "say the same whichever of two nodes sent each" do
    for picks <- 0..31 do
      {_picks, {here, there}} =
        Enum.reduce(@sent, {picks, {[], []}}, fn sent, {picks, {here, there}} ->
          if rem(picks, 2) == 0,
            do: {div(picks, 2), {[sent | here], there}},
            else: {div(picks, 2), {here, [sent | there]}}
        end)

      assert [{50, :working} | _] = states = TaskStates.merge([add_all(here), add_all(there)])
      assert TaskStates.since(states) == 40
    end
  end

  test "drop polls that said the same, but not when a state began or was last sent" do
    sent =
      [{1, :working}, {2, :input_required}] ++
        for(at <- 3..2_000, do: {at, :working}) ++ [{2_001, :completed}]

    states = add_all(sent)
    assert length(states) == 30

    assert [{2_001, :completed}, {2_000, :working} | _] = states
    assert [{1, :working}, {2, :input_required}, {3, :working} | _] = Enum.reverse(states)
  end

  test "drop the oldest when each one is a change" do
    states = add_all(for at <- 1..40, do: {at, if(rem(at, 2) == 0, do: :working, else: :failed)})
    assert length(states) == 30
    assert List.last(states) == {11, :failed}
  end

  # The other state was sent by another node, so this one can drop the first poll after it.
  test "still say about when a state began after many polls" do
    last = 6 * 60 * 60
    states = add_all(for at <- 0..last//5, do: {at, :working})

    for minutes <- [12, 20, 30] do
      other = last - minutes * 60 - 1
      since = TaskStates.since(TaskStates.merge([states, [{other, :input_required}]]))
      assert since > other
      assert since - other < 3 * 60
    end
  end
end
