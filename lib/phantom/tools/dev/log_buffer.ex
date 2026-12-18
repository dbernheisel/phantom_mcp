defmodule Phantom.Tools.Dev.LogBuffer do
  @moduledoc """
  Keeps the latest log lines in memory for the `get_logs` tool of
  `Phantom.Tools.Dev`. Add it to your application's supervision tree, in
  development only:

      children =
        [
          # ...
        ] ++ if(Mix.env() == :dev, do: [Phantom.Tools.Dev.LogBuffer], else: [])

  It installs a `:logger` handler that writes each line into a fixed number
  of slots, overwriting the oldest, so it never grows past `:max_lines`.

  Options:

  - `:max_lines` - lines kept. Default `1_000`.
  - `:name` - the buffer's name, for more than one. Default
    `Phantom.Tools.Dev.LogBuffer`.
  """

  use GenServer

  @default_max 1_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc """
  The buffered lines, oldest first, as `%{seq, time, level, message, module}`
  maps. Returns `:error` when no buffer of that name is running.
  """
  def lines(name \\ __MODULE__) do
    if :ets.whereis(name) == :undefined do
      :error
    else
      lines =
        name
        |> :ets.tab2list()
        |> Enum.map(fn {_slot, line} -> line end)
        |> Enum.sort_by(& &1.seq)

      {:ok, lines}
    end
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)
    max = Keyword.get(opts, :max_lines, @default_max)
    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    counter = :atomics.new(1, signed: false)

    :ok =
      :logger.add_handler(name, __MODULE__, %{
        config: %{table: table, counter: counter, max: max}
      })

    {:ok, name}
  end

  @impl GenServer
  def terminate(_reason, name) do
    :logger.remove_handler(name)
  end

  @doc false
  # The `:logger` handler callback. Runs in the process that logged.
  def log(event, %{config: %{table: table, counter: counter, max: max}}) do
    seq = :atomics.add_get(counter, 1, 1)

    line = %{
      seq: seq,
      time: event.meta.time,
      level: event.level,
      module: event.meta |> Map.get(:mfa) |> module(),
      message: message(event)
    }

    :ets.insert(table, {rem(seq, max), line})
  end

  defp message(event) do
    event
    |> :logger_formatter.format(%{single_line: true, template: [:msg]})
    |> IO.chardata_to_string()
  end

  defp module({module, _function, _arity}), do: inspect(module)
  defp module(_), do: nil
end
