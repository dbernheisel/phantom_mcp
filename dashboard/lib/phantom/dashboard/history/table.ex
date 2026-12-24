defmodule Phantom.Dashboard.History.Table do
  @moduledoc false
  # The bounded ETS table that both history stores write to and read from.
  #
  # An entry's row is keyed by a sequence number from an atomic counter, so the
  # table is in recorded order and a full table has the newest `max_entries`
  # numbers. An elicitation's row is keyed by `{:elicitation, id}`, as it's updated
  # once it's resolved, and a task's by `{:task, id}`, as it's updated each time its
  # state is sent. A rejection's is keyed by `{:rejection, seq}`, with a counter of its own.
  # Erlang orders integers before atoms before tuples, so the rows are the entries, then
  # the bound's own row, then the elicitations, rejections and tasks.

  @entry_keys [:trace_id, :trace_origin, :client_name, :client_version, :task_id]
  @filters [:method, :name, :session_id, :since, :until] ++ @entry_keys
  @default_max_entries 1_000

  # Which of the counter's numbers is whose.
  @entry_seq 1
  @rejection_seq 2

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
    counter = :atomics.new(2, signed: false)
    :atomics.put(counter, @entry_seq, last_seq(name))
    :atomics.put(counter, @rejection_seq, last_rejection_seq(name))
    :ets.insert(name, {:bound, counter, max_entries})
    drop_entries(name, counter, max_entries)
    drop_rejections(name, counter, max_entries)
    drop_ended_elicitations(name)
    drop_tasks(name, max_entries)
  end

  defp last_seq(name) do
    case :ets.prev(name, :bound) do
      :"$end_of_table" -> 0
      seq -> seq
    end
  end

  # An atom, so it's after every number.
  defp last_rejection_seq(name) do
    case :ets.prev(name, {:rejection, :last}) do
      {:rejection, seq} -> seq
      _another -> 0
    end
  end

  def record(name, %{at: at, method: method} = entry) when is_integer(at) do
    [{:bound, counter, max_entries}] = :ets.lookup(name, :bound)
    seq = :atomics.add_get(counter, @entry_seq, 1)
    row = {seq, at, method, Map.get(entry, :name), Map.get(entry, :session_id), entry}
    :ets.insert(name, row)
    drop_entries(name, counter, max_entries)
  end

  def trim(name, keep) when is_integer(keep) and keep >= 0 do
    [{:bound, counter, _max_entries}] = :ets.lookup(name, :bound)
    drop_entries(name, counter, keep)
    drop_rejections(name, counter, keep)

    name
    |> all_elicitations()
    |> Enum.drop(keep)
    |> Enum.each(&drop_elicitation(name, &1))

    drop_tasks(name, keep)
  end

  defp drop_entries(name, counter, keep),
    do: drop_through(name, :atomics.get(counter, @entry_seq) - keep)

  # Drops from the oldest row up, not only the row that just passed the bound,
  # so a row that a slow writer inserts late is dropped by the next one.
  defp drop_through(name, last) do
    case :ets.first(name) do
      seq when is_integer(seq) and seq <= last ->
        :ets.delete(name, seq)
        drop_through(name, last)

      _newer_or_bound ->
        :ok
    end
  end

  def record_rejection(name, %{at: at} = rejection) when is_integer(at) do
    [{:bound, counter, max_entries}] = :ets.lookup(name, :bound)
    seq = :atomics.add_get(counter, @rejection_seq, 1)
    :ets.insert(name, {{:rejection, seq}, rejection})
    drop_rejections(name, counter, max_entries)
  end

  def rejections(name),
    do: :ets.select_reverse(name, [{{{:rejection, :_}, :"$1"}, [], [:"$1"]}])

  defp drop_rejections(name, counter, keep),
    do: drop_rejections_through(name, :atomics.get(counter, @rejection_seq) - keep)

  defp drop_rejections_through(name, last) do
    case :ets.next(name, {:rejection, 0}) do
      {:rejection, seq} = oldest when seq <= last ->
        :ets.delete(name, oldest)
        drop_rejections_through(name, last)

      _newer_or_another ->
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
  last sent, and a hash of the task. An entry has one version, and so has a rejection.
  """
  def versions(name) do
    name
    |> :ets.select([
      {{:"$1", :_, :_, :_, :_, :_}, [], [{{:"$1", nil}}]},
      {{{:rejection, :"$1"}, :_}, [], [{{{{:rejection, :"$1"}}, nil}}]},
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

  defp row_pattern, do: {:_, :"$1", :"$2", :"$3", :"$4", :"$5"}

  defp guards(filters), do: filters |> Keyword.validate!(@filters) |> Enum.map(&guard/1)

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
