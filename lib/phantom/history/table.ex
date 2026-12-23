defmodule Phantom.History.Table do
  @moduledoc false
  # The bounded ETS table that both history stores write to and read from.
  #
  # Rows are keyed by a sequence number from an atomic counter, so the table is
  # in recorded order and a full table has the newest `max_entries` numbers.

  @filters [:method, :name, :session_id, :since, :until]
  @default_max_entries 1_000

  def default_max_entries, do: @default_max_entries

  def create(name) do
    :ets.new(name, [
      :named_table,
      :public,
      :ordered_set,
      read_concurrency: true,
      write_concurrency: true
    ])
  end

  # Numbers continue after the rows already in the table. The bound's own row
  # sorts after them, because Erlang orders atoms after integers.
  def set_bound(name, max_entries) when is_integer(max_entries) and max_entries > 0 do
    counter = :atomics.new(1, signed: false)
    :atomics.put(counter, 1, last_seq(name))
    :ets.insert(name, {:bound, counter, max_entries})
    :ok
  end

  defp last_seq(name) do
    case :ets.last(name) do
      :"$end_of_table" -> 0
      seq -> seq
    end
  end

  def next_row(name, %{at: at, method: method} = entry) when is_integer(at) do
    [{:bound, counter, _max_entries}] = :ets.lookup(name, :bound)
    seq = :atomics.add_get(counter, 1, 1)
    {seq, at, method, Map.get(entry, :name), Map.get(entry, :session_id), entry}
  end

  def insert(name, row), do: :ets.insert(name, row)

  @doc "Drops the rows past the bound, and returns their numbers."
  def drop_past_bound(name) do
    [{:bound, _counter, max_entries}] = :ets.lookup(name, :bound)
    keep_newest(name, max_entries)
  end

  @doc "Drops all but the newest `keep` rows, and returns their numbers."
  def keep_newest(name, keep) when is_integer(keep) and keep >= 0 do
    [{:bound, counter, _max_entries}] = :ets.lookup(name, :bound)
    drop_through(name, :atomics.get(counter, 1) - keep, [])
  end

  # Drops from the oldest row up, not only the row that just passed the bound,
  # so a row that a slow writer inserts late is dropped by the next one.
  defp drop_through(name, last, dropped) do
    case :ets.first(name) do
      seq when is_integer(seq) and seq <= last ->
        :ets.delete(name, seq)
        drop_through(name, last, [seq | dropped])

      _newer_or_bound ->
        dropped
    end
  end

  def list(name, filters) do
    :ets.select_reverse(name, [{row_pattern(), guards(filters), [:"$5"]}])
  end

  def counts(name, filters) do
    name
    |> :ets.select([{row_pattern(), guards(filters), [{{:"$2", :"$3"}}]}])
    |> Enum.frequencies()
  end

  defp row_pattern, do: {:_, :"$1", :"$2", :"$3", :"$4", :"$5"}

  defp guards(filters), do: filters |> Keyword.validate!(@filters) |> Enum.map(&guard/1)

  defp guard({:since, at}) when is_integer(at), do: {:>=, :"$1", at}
  defp guard({:until, at}) when is_integer(at), do: {:<, :"$1", at}
  defp guard({:method, method}), do: {:"=:=", :"$2", {:const, method}}
  defp guard({:name, name}), do: {:"=:=", :"$3", {:const, name}}
  defp guard({:session_id, session_id}), do: {:"=:=", :"$4", {:const, session_id}}
end
