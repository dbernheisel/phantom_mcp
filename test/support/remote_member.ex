defmodule Phantom.Test.RemoteMember do
  @moduledoc """
  A process on another node that calls `Phantom.Tracker` as itself.

  It answers every `GenServer.call` with `{:called, node(), request}` and
  forwards every other message to the test that started it, as
  `{member_pid, message}`. It ends with the test or on `stop/1`.
  """

  @doc """
  Start a member on `node` that applies each `{function, args}` to
  `Phantom.Tracker`, with `:self` in `args` standing for the member's pid.
  Returns `{pid, results}`.
  """
  def start(node, calls) do
    pid = Node.spawn(node, __MODULE__, :init, [self(), calls])

    receive do
      {^pid, :ready, results} -> {pid, results}
    after
      5_000 -> raise "member on #{node} did not start"
    end
  end

  def stop(pid), do: send(pid, :stop)

  @doc false
  def init(test, calls) do
    Process.monitor(test)

    results =
      for {function, args} <- calls do
        args = Enum.map(args, &if(&1 == :self, do: self(), else: &1))
        apply(Phantom.Tracker, function, args)
      end

    send(test, {self(), :ready, results})
    loop(test)
  end

  defp loop(test) do
    receive do
      :stop ->
        :ok

      {:DOWN, _ref, :process, ^test, _reason} ->
        :ok

      {:"$gen_call", from, request} ->
        GenServer.reply(from, {:called, node(), request})
        loop(test)

      message ->
        send(test, {self(), message})
        loop(test)
    end
  end
end
