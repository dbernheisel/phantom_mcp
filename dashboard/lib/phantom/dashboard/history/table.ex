defmodule Phantom.Dashboard.History.Table do
  @moduledoc false
  # The bounded ETS table that both history stores write to and read from.
  #
  # An entry's row is keyed by a sequence number from an atomic counter, so the
  # table is in recorded order and a full table has the newest `max_entries`
  # numbers. An elicitation's row is keyed by `{:elicitation, id}`, as it's updated
  # once it's resolved, and a task's by `{:task, id}`, as it's updated each time its
  # state is sent. An auth failure, and a request that isn't a call, is an entry too, but
  # its row is keyed by `{kind, seq}`, with a sequence and a bound of its own, as there can
  # be many of them for each call. Erlang orders integers before atoms before tuples, so
  # the rows are the calls, then the bound's own row, then each of the other kinds.

  @entry_keys [:trace_id, :trace_origin, :client_name, :client_version, :principal, :task_id]
  @filters [:method, :name, :session_id, :since, :until] ++ @entry_keys ++ [kind: nil]
  @default_max_entries 1_000

  # Which of the counter's numbers is the last of each kind.
  @last %{call: 1, auth_failure: 2, request: 3}
  @other_kinds [:auth_failure, :request]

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

  # Numbers continue after the rows already in the table.
  def set_bound(name, max_entries) when is_integer(max_entries) and max_entries > 0 do
    counter = :atomics.new(map_size(@last), signed: false)
    for {kind, last} <- @last, do: :atomics.put(counter, last, last_seq(name, kind))
    :ets.insert(name, {:bound, counter, max_entries})
    for {kind, _last} <- @last, do: drop_entries(name, counter, kind, max_entries)
    drop_ended_elicitations(name)
    drop_tasks(name, max_entries)
  end

  # An atom is after every number.
  defp last_seq(name, kind), do: seq(kind, :ets.prev(name, key(kind, :bound))) || 0

  def record(name, %{at: at} = entry) when is_integer(at) do
    kind = kind(entry)
    [{:bound, counter, max_entries}] = :ets.lookup(name, :bound)
    key = key(kind, :atomics.add_get(counter, @last[kind], 1))
    row = {key, at, entry[:method], entry[:name], entry[:session_id], entry}
    :ets.insert(name, row)
    drop_entries(name, counter, kind, max_entries)
  end

  defp kind(%{kind: kind}) when kind in @other_kinds, do: kind
  defp kind(%{method: _method}), do: :call

  defp key(:call, seq), do: seq
  defp key(kind, seq), do: {kind, seq}

  defp seq(:call, seq) when is_integer(seq), do: seq
  defp seq(kind, {kind, seq}), do: seq
  defp seq(_kind, _another), do: nil

  def trim(name, keep) when is_integer(keep) and keep >= 0 do
    [{:bound, counter, _max_entries}] = :ets.lookup(name, :bound)
    for {kind, _last} <- @last, do: drop_entries(name, counter, kind, keep)

    name
    |> all_elicitations()
    |> Enum.drop(keep)
    |> Enum.each(&drop_elicitation(name, &1))

    drop_tasks(name, keep)
  end

  defp drop_entries(name, counter, kind, keep),
    do: drop_through(name, kind, :atomics.get(counter, @last[kind]) - keep)

  # Drops from the oldest row up, not only the row that just passed the bound,
  # so a row that a slow writer inserts late is dropped by the next one.
  defp drop_through(name, kind, last) do
    key = :ets.next(name, key(kind, 0))
    seq = seq(kind, key)

    if seq && seq <= last do
      :ets.delete(name, key)
      drop_through(name, kind, last)
    else
      :ok
    end
  end

  def record_elicitation(name, %{id: id, requested_at: at} = elicitation) when is_integer(at) do
    :ets.insert(name, {{:elicitation, id}, elicitation[:outcome], elicitation})
    drop_ended_elicitations(name)
  end

  # One that was dropped, or never recorded, stays out.
  def resolve_elicitation(name, id, %{outcome: outcome} = resolution) do
    key = {:elicitation, id}

    for {^key, _outcome, elicitation} <- :ets.lookup(name, key) do
      resolved = Map.merge(elicitation, resolution)
      :ets.update_element(name, key, [{2, outcome}, {3, resolved}])
    end

    drop_ended_elicitations(name)
  end

  # Nothing is written when one lapses, so a read drops it.
  def elicitations(name) do
    drop_ended_elicitations(name)
    all_elicitations(name)
  end

  defp all_elicitations(name) do
    name
    |> :ets.select([{{{:elicitation, :_}, :_, :"$1"}, [], [:"$1"]}])
    |> Enum.sort_by(& &1.requested_at, :desc)
  end

  # What's waiting is kept past the bound. Each has a handler that waits for it,
  # which bounds how many there are.
  defp drop_ended_elicitations(name) do
    [{:bound, _counter, max_entries}] = :ets.lookup(name, :bound)
    now = System.system_time(:microsecond)

    name
    |> all_elicitations()
    |> Enum.drop(max_entries)
    |> Enum.reject(&waiting?(&1, now))
    |> Enum.each(&drop_elicitation(name, &1))
  end

  # One that never expires could wait for a handler that a restart ended, so it
  # isn't kept past the bound.
  defp waiting?(%{expires_at: expires_at} = elicitation, now),
    do: is_nil(elicitation[:outcome]) and is_integer(expires_at) and expires_at > now

  # Not one with the same ID that was asked again in the meantime.
  defp drop_elicitation(name, %{id: id} = elicitation),
    do: :ets.delete_object(name, {{:elicitation, id}, elicitation[:outcome], elicitation})

  # Only a new one can pass the bound, so a poll of a task doesn't read the others.
  def update_task(name, id, fun) do
    key = {:task, id}

    case :ets.lookup(name, key) do
      [{^key, _version, previous}] ->
        insert_task(name, key, fun.(previous))

      [] ->
        insert_task(name, key, fun.(nil))
        [{:bound, _counter, max_entries}] = :ets.lookup(name, :bound)
        drop_tasks(name, max_entries)
    end
  end

  # What's added to a task without its state being sent again is a new version too.
  defp insert_task(name, key, %{sent_at: at} = task) when is_integer(at) do
    :ets.insert(name, {key, {at, :erlang.phash2(task)}, task})
    :ok
  end

  def tasks(name) do
    name
    |> :ets.select([{{{:task, :_}, :_, :"$1"}, [], [:"$1"]}])
    |> Enum.sort_by(& &1.sent_at, :desc)
  end

  defp drop_tasks(name, keep) do
    name
    |> :ets.select([{{{:task, :"$1"}, :"$2", :_}, [], [{{:"$2", :"$1"}}]}])
    |> Enum.sort(:desc)
    |> Enum.drop(keep)
    |> Enum.each(fn {_version, id} -> :ets.delete(name, {:task, id}) end)
  end

  @doc """
  Each row's key, with what tells its versions apart: when an elicitation was asked,
  as the same question can be asked again, and its outcome, or when a task's state was
  last sent, and a hash of the task. An entry has one version.
  """
  def versions(name) do
    name
    |> :ets.select([
      {{:"$1", :_, :_, :_, :_, :_}, [], [{{:"$1", nil}}]},
      {{{:elicitation, :"$1"}, :"$2", :"$3"}, [],
       [{{{{:elicitation, :"$1"}}, {{{:map_get, :requested_at, :"$3"}, :"$2"}}}}]},
      {{{:task, :"$1"}, :"$2", :_}, [], [{{{{:task, :"$1"}}, :"$2"}}]}
    ])
    |> MapSet.new()
  end

  def list(name, filters) do
    :ets.select_reverse(name, [{row_pattern(), guards(filters), [:"$5"]}])
  end

  def counts(name, filters) do
    name
    |> :ets.select([{row_pattern(), guards(filters), [{{:"$2", :"$3"}}]}])
    |> Enum.frequencies()
  end

  defp row_pattern, do: {:"$6", :"$1", :"$2", :"$3", :"$4", :"$5"}

  # Without a kind, these are the calls.
  defp guards(filters) do
    filters
    |> Keyword.validate!(@filters)
    |> Enum.map(&guard/1)
  end

  defp guard({:kind, nil}), do: {:is_integer, :"$6"}

  # A guard that fails, as this does for a call's key, doesn't match.
  defp guard({:kind, kind}) when kind in @other_kinds,
    do: {:"=:=", {:element, 1, :"$6"}, kind}

  defp guard({:kind, kind}) do
    raise ArgumentError,
          "expected :kind to be one of #{inspect(@other_kinds)}, got: #{inspect(kind)}"
  end

  defp guard({:since, at}) when is_integer(at), do: {:>=, :"$1", at}
  defp guard({:until, at}) when is_integer(at), do: {:<, :"$1", at}
  defp guard({:method, method}), do: {:"=:=", :"$2", {:const, method}}
  defp guard({:name, name}), do: {:"=:=", :"$3", {:const, name}}
  defp guard({:session_id, session_id}), do: {:"=:=", :"$4", {:const, session_id}}

  # As with a name, `nil` matches an entry without the key too.
  defp guard({key, nil}) when key in @entry_keys,
    do: {:orelse, {:not, {:is_map_key, key, :"$5"}}, {:"=:=", {:map_get, key, :"$5"}, nil}}

  defp guard({key, value}) when key in @entry_keys,
    do: {:"=:=", {:map_get, key, :"$5"}, {:const, value}}
end
