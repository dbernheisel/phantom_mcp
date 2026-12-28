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
    opts = [name: name, max_entries: ctx[:max_entries] || @max_entries]
    start_supervised!({store, opts ++ store_options(ctx)})
    %{name: name}
  end

  defp store_options(%{store: Phantom.Dashboard.History.DETSStore, tmp_dir: tmp_dir}),
    do: [path: Path.join([tmp_dir, "new", "history.dets"])]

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

  test "filters by trace, client and task", %{store: store, name: name} = ctx do
    record_all(ctx, [
      entry(1),
      entry(2, %{trace_id: "t1", trace_origin: :client, client_name: "a", client_version: "1"}),
      entry(3, %{trace_id: "t1", trace_origin: :generated, client_name: "a", client_version: "2"}),
      entry(4, %{client_name: nil, task_id: "task-1", principal: "user:ada"})
    ])

    assert recorded_at(store.list(name, trace_id: "t1")) == [3, 2]
    assert recorded_at(store.list(name, trace_origin: :client)) == [2]
    assert recorded_at(store.list(name, client_name: "a", client_version: "2")) == [3]
    assert recorded_at(store.list(name, client_name: nil)) == [4, 1]
    assert recorded_at(store.list(name, task_id: "task-1")) == [4]
    assert recorded_at(store.list(name, principal: "user:ada")) == [4]
    assert recorded_at(store.list(name, principal: nil)) == [3, 2, 1]
    assert store.counts(name, trace_id: "t1") == %{{"tools/call", "greet"} => 2}
  end

  defp elicitation(id, attrs \\ %{}) do
    Map.merge(
      %{id: id, requested_at: id, expires_at: nil, outcome: nil, resolved_at: nil},
      attrs
    )
  end

  defp ids(elicitations), do: Enum.map(elicitations, & &1.id)

  defp in_an_hour, do: System.system_time(:microsecond) + 3_600_000_000

  test "keeps one record for each elicitation, newest first",
       %{store: store, name: name} = ctx do
    assert store.elicitations(name) == []

    for id <- 1..2, do: :ok = store.record_elicitation(name, elicitation(id))
    :ok = store.resolve_elicitation(name, 1, %{outcome: :accepted, resolved_at: 5})
    :ok = store.resolve_elicitation(name, :missing, %{outcome: :accepted, resolved_at: 5})

    assert store.elicitations(name) ==
             [elicitation(2), elicitation(1, %{outcome: :accepted, resolved_at: 5})]

    record_all(ctx, [entry(1)])
    assert recorded_at(store.list(name, [])) == [1]
    assert store.counts(name, []) == %{{"tools/call", "greet"} => 1}
  end

  test "past the bound, drops the oldest elicitations that aren't waiting",
       %{store: store, name: name} = ctx do
    waiting = %{expires_at: in_an_hour()}
    :ok = store.record_elicitation(name, elicitation(1, waiting))
    :ok = store.record_elicitation(name, elicitation(2, waiting))
    :ok = store.record_elicitation(name, elicitation(3, %{expires_at: 1}))
    :ok = store.resolve_elicitation(name, 2, %{outcome: :declined, resolved_at: 5})

    for id <- 4..(@max_entries + 3),
        do: :ok = store.record_elicitation(name, elicitation(id))

    # Calls have a bound of their own.
    record_all(ctx, Enum.map(1..(@max_entries * 2), &entry/1))

    assert ids(store.elicitations(name)) == Enum.to_list((@max_entries + 3)..4//-1) ++ [1]
    assert length(store.list(name, [])) == @max_entries
  end

  @tag max_entries: 1
  test "is back within the bound once elicitations stop waiting", %{store: store, name: name} do
    :ok = store.record_elicitation(name, elicitation(1, %{expires_at: in_an_hour()}))
    :ok = store.record_elicitation(name, elicitation(2, %{expires_at: in_an_hour()}))
    :ok = store.record_elicitation(name, elicitation(3, %{expires_at: in_an_hour()}))
    assert ids(store.elicitations(name)) == [3, 2, 1]

    for id <- [2, 3], do: resolve(store, name, id)
    assert kept_ids(name) == [1, 3]

    resolve(store, name, 1)
    assert kept_ids(name) == [3]
  end

  @tag max_entries: 1
  test "is back within the bound once elicitations lapse", %{store: store, name: name} do
    soon = System.system_time(:microsecond) + 50_000
    :ok = store.record_elicitation(name, elicitation(1, %{expires_at: soon}))
    :ok = store.record_elicitation(name, elicitation(2, %{expires_at: soon}))
    assert ids(store.elicitations(name)) == [2, 1]

    receive do
    after
      60 -> :ok
    end

    assert ids(store.elicitations(name)) == [2]
    assert kept_ids(name) == [2]
  end

  # A read drops some too, so this doesn't go through the store.
  defp kept_ids(name), do: for({{:elicitation, id}, _, _} <- :ets.tab2list(name), do: id)

  defp resolve(store, name, id),
    do: :ok = store.resolve_elicitation(name, id, %{outcome: :accepted, resolved_at: 5})

  test "trims elicitations too, even waiting ones", %{store: store, name: name} do
    for id <- 1..3,
        do: :ok = store.record_elicitation(name, elicitation(id, %{expires_at: in_an_hour()}))

    :ok = store.trim(name, 1)
    assert ids(store.elicitations(name)) == [3]
    :ok = store.trim(name, 0)
    assert store.elicitations(name) == []
  end

  defp put_task(%{store: store, name: name}, id, sent_at),
    do: :ok = store.update_task(name, id, fn _previous -> task(id, sent_at) end)

  defp task(id, sent_at),
    do: %{id: id, status: :working, sent_at: sent_at, states: [{sent_at, :working}]}

  test "keeps one record for each task, the last sent first", %{store: store, name: name} = ctx do
    assert store.tasks(name) == []
    for {id, at} <- [{"t1", 1}, {"t2", 2}], do: put_task(ctx, id, at)

    test = self()

    :ok =
      store.update_task(name, "t1", fn previous ->
        send(test, {:previous, previous})
        %{previous | status: :completed, sent_at: 3}
      end)

    assert_received {:previous, previous}
    assert previous == task("t1", 1)
    assert store.tasks(name) == [%{previous | status: :completed, sent_at: 3}, task("t2", 2)]

    record_all(ctx, [entry(1)])
    assert recorded_at(store.list(name, [])) == [1]
    assert store.elicitations(name) == []
  end

  test "past the bound, drops the tasks that were sent longest ago",
       %{store: store, name: name} = ctx do
    for n <- 1..@max_entries, do: put_task(ctx, "t#{n}", n)
    put_task(ctx, "t1", @max_entries + 1)
    record_all(ctx, Enum.map(1..(@max_entries * 2), &entry/1))
    assert length(store.tasks(name)) == @max_entries

    put_task(ctx, "new", @max_entries + 2)
    assert ["new", "t1" | rest] = ids(store.tasks(name))
    assert rest == for(n <- @max_entries..3//-1, do: "t#{n}")
  end

  test "trims tasks too", %{store: store, name: name} = ctx do
    for n <- 1..3, do: put_task(ctx, "t#{n}", n)
    :ok = store.trim(name, 1)
    assert ids(store.tasks(name)) == ["t3"]
    :ok = store.trim(name, 0)
    assert store.tasks(name) == []
  end

  defp fail_auth(%{store: store, name: name}, range),
    do: for(at <- range, do: :ok = store.record(name, auth_failure(at)))

  defp auth_failure(at), do: %{kind: :auth_failure, at: at, reason: :forbidden}

  test "keeps auth failures, newest first, apart from the calls",
       %{store: store, name: name} = ctx do
    assert store.list(name, kind: :auth_failure) == []
    fail_auth(ctx, 1..2)
    record_all(ctx, [entry(1)])

    assert store.list(name, kind: :auth_failure) == [
             auth_failure(2),
             auth_failure(1)
           ]

    assert store.list(name, kind: :auth_failure, since: 2) == [auth_failure(2)]
    assert store.counts(name, kind: :auth_failure) == %{{nil, nil} => 2}

    assert recorded_at(store.list(name, [])) == [1]
    assert store.counts(name, []) == %{{"tools/call", "greet"} => 1}
    assert store.tasks(name) == []
    assert store.elicitations(name) == []
  end

  test "past the bound, auth failures drop the oldest of their own and nothing else",
       %{store: store, name: name} = ctx do
    record_all(ctx, Enum.map(1..@max_entries, &entry/1))
    put_task(ctx, "t1", 1)
    fail_auth(ctx, 1..(@max_entries * 3))

    assert recorded_at(store.list(name, kind: :auth_failure)) ==
             Enum.to_list((@max_entries * 3)..(@max_entries * 2 + 1)//-1)

    assert recorded_at(store.list(name, [])) == Enum.to_list(@max_entries..1//-1)
    assert ids(store.tasks(name)) == ["t1"]

    record_all(ctx, Enum.map(1..(@max_entries * 2), &entry/1))
    assert length(store.list(name, kind: :auth_failure)) == @max_entries
  end

  test "trims auth failures too", %{store: store, name: name} = ctx do
    fail_auth(ctx, 1..3)
    :ok = store.trim(name, 1)
    assert recorded_at(store.list(name, kind: :auth_failure)) == [3]
    :ok = store.trim(name, 0)
    assert store.list(name, kind: :auth_failure) == []
    fail_auth(ctx, 4..4)
    assert recorded_at(store.list(name, kind: :auth_failure)) == [4]
  end

  test "keeps requests that aren't calls apart too, to a bound of their own",
       %{store: store, name: name} = ctx do
    request = &entry(&1, %{kind: :request, method: "tools/list", name: nil})
    record_all(ctx, Enum.map(1..@max_entries, &entry/1))
    fail_auth(ctx, 1..2)
    record_all(ctx, Enum.map(1..(@max_entries * 2), request))

    requests = store.list(name, kind: :request)
    assert recorded_at(requests) == Enum.to_list((@max_entries * 2)..(@max_entries + 1)//-1)
    assert store.list(name, kind: :request, since: @max_entries * 2) == [hd(requests)]
    assert store.counts(name, kind: :request) == %{{"tools/list", nil} => @max_entries}

    assert recorded_at(store.list(name, [])) == Enum.to_list(@max_entries..1//-1)
    assert recorded_at(store.list(name, kind: :auth_failure)) == [2, 1]
    assert store.tasks(name) == []

    :ok = store.trim(name, 0)
    assert store.list(name, kind: :request) == []
  end

  test "refuses a filter it doesn't know", %{store: store, name: name} do
    assert_raise ArgumentError, ~r/:sesion/, fn -> store.list(name, sesion: "s1") end
    assert_raise ArgumentError, ~r/:sesion/, fn -> store.counts(name, sesion: "s1") end
    assert_raise ArgumentError, ~r/:call/, fn -> store.list(name, kind: :call) end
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
