defmodule Phantom.Tools.Runtime.ErrorBuffer do
  @moduledoc """
  Keeps the latest errors this node logs, for the `runtime_errors` tool of
  `Phantom.Tools.Runtime`. Add it to your application's supervision tree:

      children = [
        # ...
        Phantom.Tools.Runtime.ErrorBuffer
      ]

  Without it, `runtime_errors` sees only the errors logged while it listens.

  It installs a `:logger` handler for level `:error` and above that writes
  each error into a fixed number of slots, overwriting the oldest, so it never
  grows past `:max_errors`. The handler runs in the process that logged, and
  keeps who logged, where, the reason and the stacktrace without arguments;
  never a crash report's state or last message. An exception's message is
  kept as it reads, cut to 500 characters, so a `MatchError` or `KeyError`
  keeps the term it shows, as your logs do.

  Options:

  - `:max_errors` - errors kept. Default `500`.
  - `:name` - the buffer's name, for more than one. Default
    `Phantom.Tools.Runtime.ErrorBuffer`.

  ```mermaid
  stateDiagram-v2
    [*] --> Listening: init adds the logger handler
    Listening --> Listening: an error is logged (written by the handler, not this process)
    Listening --> [*]: terminate removes the handler
  ```
  """

  use GenServer

  alias Phantom.Tools.Runtime.Collect

  @default_max 500
  @max_frames 20
  @max_why 500

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc false
  # The buffered errors, oldest first, with how many were logged and how many
  # are kept. `:error` when no buffer of that name is running on this node.
  def read(name) do
    if :ets.whereis(name) == :undefined do
      :error
    else
      [{:counter, counter, max}] = :ets.lookup(name, :counter)

      errors =
        name
        |> :ets.select([{{:_, :"$1"}, [{:is_map, :"$1"}], [:"$1"]}])
        |> Enum.sort_by(& &1.seq)

      {:ok, %{errors: errors, logged: :atomics.get(counter, 1), max: max}}
    end
  catch
    # The buffer stopped while we read.
    :error, :badarg -> :error
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = Keyword.fetch!(opts, :name)
    max = Keyword.get(opts, :max_errors, @default_max)
    table = :ets.new(name, [:named_table, :public, :set, write_concurrency: true])
    counter = :atomics.new(1, signed: false)
    :ets.insert(table, {:counter, counter, max})

    case :logger.add_handler(name, __MODULE__, %{
           level: :error,
           config: %{table: table, counter: counter, max: max}
         }) do
      :ok -> {:ok, name}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def terminate(_reason, name) do
    :logger.remove_handler(name)
  end

  @doc false
  # The `:logger` handler callback. Runs in the process that logged.
  def log(event, %{config: %{table: table, counter: counter, max: max}}) do
    seq = :atomics.add_get(counter, 1, 1)
    :ets.insert(table, {rem(seq, max), error(event, seq)})
  end

  # `:logger` removes a handler that raises, so a term this can't describe,
  # such as an exception whose message/1 raises, is kept as unreadable.
  defp error(event, seq) do
    describe(event, seq)
  rescue
    _ ->
      %{
        seq: seq,
        time: event.meta.time,
        level: event.level,
        pid: inspect(self()),
        who: nil,
        where: nil,
        why: "unreadable error",
        why_key: "unreadable",
        stacktrace: []
      }
  end

  defp describe(%{level: level, meta: meta} = event, seq) do
    {why, why_key, stack} = reason(event)

    %{
      seq: seq,
      time: meta.time,
      level: level,
      pid: inspect(meta[:pid] || self()),
      who: who(meta),
      where: where(meta, stack),
      why: why,
      why_key: why_key,
      stacktrace: stack |> Enum.take(@max_frames) |> Enum.map(&Collect.format_entry/1)
    }
  end

  # Who failed: the logging process, by its registered name, label or initial
  # call. The handler runs in that process, so these are its own.
  defp who(%{registered_name: name}), do: inspect(name)

  defp who(_meta) do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) -> inspect(name)
      _ -> label_or_initial_call()
    end
  end

  defp label_or_initial_call do
    case Process.get(:"$process_label") do
      nil -> initial_call()
      label -> inspect(label)
    end
  end

  defp initial_call do
    case Process.get(:"$initial_call") do
      {_, _, _} = mfa -> Collect.format_mfa(mfa)
      _ -> self() |> Process.info(:initial_call) |> elem(1) |> Collect.format_mfa()
    end
  end

  # Where it failed: the top of the crash's stack, or else the log call.
  defp where(_meta, [frame | _]), do: Collect.format_entry(frame)

  defp where(%{mfa: {module, function, arity}} = meta, []) do
    location = if meta[:file], do: [file: meta.file, line: meta[:line]], else: []
    Exception.format_stacktrace_entry({module, function, arity, location})
  end

  defp where(_meta, []), do: nil

  # Why: the exception or exit reason of a crash, or the logged message. The
  # key groups the same failure: an exception's module, an exit's class, a
  # message with its numbers folded.
  defp reason(%{meta: %{crash_reason: {exception, stack}}})
       when is_exception(exception) and is_list(stack) do
    name = inspect(exception.__struct__)
    {truncate("#{name}: #{Exception.message(exception)}"), name, stack}
  end

  defp reason(%{meta: %{crash_reason: {reason, stack}}}) when is_list(stack) do
    class = exit_class(reason)
    {"exit: #{class}", "exit: #{class}", stack}
  end

  defp reason(%{msg: {:report, %{label: label}}}) do
    why = "report: #{inspect(label)}"
    {why, why, []}
  end

  defp reason(event) do
    message =
      event
      |> :logger_formatter.format(%{single_line: true, template: [:msg], chars_limit: @max_why})
      |> IO.chardata_to_string()
      |> truncate()

    {message, String.replace(message, ~r/\d+/, "N"), []}
  end

  # An exit's reason without the terms it carries, which can hold a call's
  # message: {:timeout, {GenServer, :call, [pid, request, 5000]}} is
  # ":timeout in GenServer.call/3".
  defp exit_class(reason) when is_atom(reason), do: inspect(reason)

  defp exit_class({reason, {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: "#{exit_class(reason)} in #{Exception.format_mfa(module, function, length(args))}"

  defp exit_class(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: inspect(elem(reason, 0))

  defp exit_class(_reason), do: "other"

  defp truncate(string) do
    if String.length(string) > @max_why,
      do: String.slice(string, 0, @max_why) <> "…",
      else: string
  end
end
