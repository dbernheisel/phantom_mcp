defmodule Phantom.DashboardTest.Traffic do
  # Repeats something until the test ends, for a page to measure.
  import ExUnit.Callbacks, only: [start_supervised!: 2]

  def repeat(fun), do: start_supervised!({Task, fn -> loop(fun) end}, id: make_ref())

  defp loop(fun) do
    fun.()
    receive after: (1 -> loop(fun))
  end
end
