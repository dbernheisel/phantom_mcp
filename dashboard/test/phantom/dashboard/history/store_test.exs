defmodule Phantom.Dashboard.History.StoreTest do
  use ExUnit.Case,
    async: true,
    parameterize: [
      %{store: Phantom.Dashboard.History.ETSStore},
      %{store: Phantom.Dashboard.History.DETSStore}
    ]

  @moduletag :tmp_dir
  @max_entries 10

  setup %{store: store} = ctx do
    name = Module.concat(store, ctx.test)
    start_supervised!({store, [name: name, max_entries: @max_entries] ++ store_options(ctx)})
    %{name: name}
  end

  defp store_options(%{store: Phantom.Dashboard.History.DETSStore, tmp_dir: tmp_dir}),
    do: [path: Path.join(tmp_dir, "history.dets")]

  defp store_options(_ctx), do: []

  defp entry(at, attrs \\ %{}) do
    Map.merge(%{at: at, method: "tools/call", name: "greet", session_id: "s1"}, attrs)
  end

  defp record_all(%{store: store, name: name}, entries),
    do: Enum.each(entries, &(:ok = store.record(name, &1)))

  defp recorded_at(entries), do: Enum.map(entries, & &1.at)

  test "lists what was recorded, newest first", %{store: store, name: name} = ctx do
    assert store.list(name, []) == []

    first = entry(1, %{duration: 12, error: {:exception, ["frame"]}})
    second = entry(2)
    record_all(ctx, [first, second])

    assert store.list(name, []) == [second, first]
  end

  test "keeps an entry that has no name or session", %{store: store, name: name} = ctx do
    ping = %{at: 1, method: "ping"}
    record_all(ctx, [ping])

    assert store.list(name, []) == [ping]
    assert store.counts(name, []) == %{{"ping", nil} => 1}
  end

  test "filters by method, name, session and time", %{store: store, name: name} = ctx do
    record_all(ctx, [
      entry(1),
      entry(2, %{name: "search"}),
      entry(3, %{method: "prompts/get"}),
      entry(4, %{session_id: "s2"})
    ])

    assert recorded_at(store.list(name, method: "tools/call")) == [4, 2, 1]
    assert recorded_at(store.list(name, name: "greet")) == [4, 3, 1]
    assert recorded_at(store.list(name, session_id: "s1")) == [3, 2, 1]
    assert recorded_at(store.list(name, since: 2)) == [4, 3, 2]
    assert recorded_at(store.list(name, until: 3)) == [2, 1]
    assert recorded_at(store.list(name, since: 2, until: 4, session_id: "s1")) == [3, 2]
    assert store.list(name, method: "tools/call", name: "missing") == []
  end

  test "refuses a filter it doesn't know", %{store: store, name: name} do
    assert_raise ArgumentError, ~r/:sesion/, fn -> store.list(name, sesion: "s1") end
    assert_raise ArgumentError, ~r/:sesion/, fn -> store.counts(name, sesion: "s1") end
  end

  test "counts entries by method and name", %{store: store, name: name} = ctx do
    record_all(ctx, [
      entry(1),
      entry(2),
      entry(3, %{session_id: "s2"}),
      entry(4, %{method: "prompts/get"})
    ])

    assert store.counts(name, []) ==
             %{{"tools/call", "greet"} => 3, {"prompts/get", "greet"} => 1}

    assert store.counts(name, session_id: "s1", method: "tools/call") ==
             %{{"tools/call", "greet"} => 2}
  end

  test "trims to the newest entries", %{store: store, name: name} = ctx do
    record_all(ctx, Enum.map(1..5, &entry/1))

    assert store.trim(name, 2) == :ok
    assert recorded_at(store.list(name, [])) == [5, 4]

    assert store.trim(name, 0) == :ok
    assert store.list(name, []) == []

    record_all(ctx, [entry(6)])
    assert recorded_at(store.list(name, [])) == [6]
  end

  test "past the bound, drops the oldest and stops growing", %{store: store, name: name} = ctx do
    record_all(ctx, Enum.map(1..@max_entries, &entry/1))
    memory = :ets.info(name, :memory)

    record_all(ctx, Enum.map((@max_entries + 1)..(@max_entries * 2), &entry/1))

    assert recorded_at(store.list(name, [])) == Enum.to_list(20..11//-1)
    assert :ets.info(name, :memory) == memory
  end

  test "stays bounded with many processes recording", %{store: store, name: name} do
    1..200
    |> Task.async_stream(&store.record(name, entry(&1)), max_concurrency: 20)
    |> Enum.each(&assert &1 == {:ok, :ok})

    assert length(store.list(name, [])) == @max_entries
  end

  test "records and reads while its process is busy", %{store: store, name: name} = ctx do
    :sys.suspend(name)
    record_all(ctx, [entry(1)])

    assert [%{at: 1}] = store.list(name, [])
    assert store.counts(name, []) == %{{"tools/call", "greet"} => 1}

    :sys.resume(name)
  end
end
