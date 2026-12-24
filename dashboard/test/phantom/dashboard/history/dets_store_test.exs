defmodule Phantom.Dashboard.History.DETSStoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Dashboard.History.DETSStore

  @moduletag :tmp_dir
  @timeout to_timeout(second: 5)

  setup %{tmp_dir: tmp_dir} = ctx do
    %{
      name: Module.concat(DETSStore, ctx.test),
      path: Path.join([tmp_dir, "new", "history.dets"])
    }
  end

  defp start_store(ctx, opts \\ []) do
    start_supervised!({DETSStore, Keyword.merge([name: ctx.name, path: ctx.path], opts)})
  end

  defp record_all(name, range) do
    for at <- range, do: :ok = DETSStore.record(name, %{at: at, method: "ping"})
  end

  defp recorded_at(name), do: name |> DETSStore.list([]) |> Enum.map(& &1.at)

  # What the store's timer does.
  defp save(name) do
    send(name, :save)
    :sys.get_state(name)
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  # What a node killed during a write leaves: the third word of a DETS file
  # says whether it was closed.
  defp mark_not_closed(path) do
    {:ok, file} = :file.open(path, [:read, :write, :raw, :binary])
    :ok = :file.pwrite(file, 8, <<0::32>>)
    :ok = :file.close(file)
  end

  test "reopens its file after its process restarts", %{name: name} = ctx do
    start_store(ctx)
    record_all(name, 1..3)

    :ok = stop_supervised(DETSStore)
    assert :ets.whereis(name) == :undefined

    start_store(ctx)
    assert recorded_at(name) == [3, 2, 1]

    record_all(name, 4..4)
    assert recorded_at(name) == [4, 3, 2, 1]
  end

  test "reopens what it last saved after its process is killed", %{name: name} = ctx do
    pid = start_store(ctx)
    record_all(name, 1..3)
    save(name)
    record_all(name, 4..4)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, @timeout
    :ok = stop_supervised(DETSStore)

    start_store(ctx)
    assert recorded_at(name) == [3, 2, 1]
  end

  test "drops the oldest entries from the file too", %{name: name} = ctx do
    start_store(ctx, max_entries: 5)
    record_all(name, 1..5)
    save(name)
    record_all(name, 6..10)
    save(name)
    assert :dets.info(name, :size) == 5

    :ok = DETSStore.trim(name, 2)
    save(name)
    assert :dets.info(name, :size) == 2
  end

  test "keeps the file bounded when recording processes are killed", %{name: name} = ctx do
    start_store(ctx, max_entries: 20)

    test = self()

    for _ <- 1..500 do
      {pid, ref} =
        spawn_monitor(fn ->
          send(test, {:recording, self()})
          record_all(name, 1..1_000)
        end)

      assert_receive {:recording, ^pid}, @timeout
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, @timeout
    end

    record_all(name, 1..20)
    save(name)

    assert length(DETSStore.list(name, [])) == 20
    assert :dets.info(name, :size) == 20
  end

  test "records and reads while the file is stalled, and saves once it recovers",
       %{name: name} = ctx do
    store = start_store(ctx, max_entries: 5)
    dets = :dets.info(name, :pid)
    :erlang.suspend_process(dets)
    :erlang.trace(store, true, [:send])
    record_all(name, 1..1)
    send(name, :save)
    assert_receive {:trace, ^store, :send, _request, ^dets}, @timeout

    recording = Task.async(fn -> record_all(name, 2..100) end)
    assert Task.yield(recording, @timeout)
    assert recorded_at(name) == [100, 99, 98, 97, 96]

    # Only the store's timer may have sent it anything.
    assert {:messages, messages} = Process.info(store, :messages)
    assert Enum.reject(messages, &(&1 == :save)) == []

    :erlang.resume_process(dets)
    save(name)
    assert :dets.info(name, :size) == 5

    :ok = stop_supervised(DETSStore)
    start_store(ctx)
    assert recorded_at(name) == [100, 99, 98, 97, 96]
  end

  @tag :capture_log
  test "restarts from its file when DETS stops", %{name: name} = ctx do
    store = start_store(ctx)
    record_all(name, 1..3)
    save(name)

    ref = Process.monitor(store)
    Process.exit(:dets.info(name, :pid), :kill)
    record_all(name, 4..4)
    send(store, :save)
    assert_receive {:DOWN, ^ref, :process, ^store, _reason}, @timeout

    :ok = stop_supervised(DETSStore)
    start_store(ctx)
    assert recorded_at(name) == [3, 2, 1]
  end

  test "saves an elicitation, and again once it's resolved", %{name: name} = ctx do
    in_an_hour = System.system_time(:microsecond) + 3_600_000_000

    start_store(ctx)

    for {id, at} <- [{"e1", 2}, {"e2", 1}] do
      elicitation = %{id: id, requested_at: at, expires_at: in_an_hour, outcome: nil}
      :ok = DETSStore.record_elicitation(name, elicitation)
    end

    record_all(name, 1..3)
    save(name)
    :ok = DETSStore.resolve_elicitation(name, "e1", %{outcome: :accepted, resolved_at: 3})
    save(name)
    assert :dets.info(name, :size) == 5
    :ok = stop_supervised(DETSStore)

    start_store(ctx, max_entries: 1)

    assert %{"e1" => %{outcome: :accepted, resolved_at: 3}, "e2" => %{outcome: nil}} =
             Map.new(DETSStore.elicitations(name), &{&1.id, &1})

    record_all(name, 4..4)
    assert recorded_at(name) == [4]

    :ok = DETSStore.trim(name, 0)
    save(name)
    assert :dets.info(name, :size) == 0
  end

  test "saves a task, again each time it's sent, and drops it with the others", ctx do
    %{name: name} = ctx
    start_store(ctx, max_entries: 2)

    send_task = fn id, at ->
      :ok = DETSStore.update_task(name, id, fn _previous -> %{id: id, sent_at: at} end)
    end

    for {id, at} <- [{"t1", 1}, {"t2", 2}], do: send_task.(id, at)
    save(name)
    send_task.("t1", 3)
    save(name)
    send_task.("t3", 4)
    save(name)
    assert :dets.info(name, :size) == 2

    :ok = stop_supervised(DETSStore)
    start_store(ctx, max_entries: 1)
    assert DETSStore.tasks(name) == [%{id: "t3", sent_at: 4}]
    save(name)
    assert :dets.info(name, :size) == 1
  end

  test "saves what is added to a task without its state being sent again", ctx do
    %{name: name} = ctx
    start_store(ctx)
    task = %{id: "t1", sent_at: 2}
    :ok = DETSStore.update_task(name, "t1", fn nil -> task end)
    save(name)
    :ok = DETSStore.update_task(name, "t1", &Map.put(&1, :name, "start_task"))
    save(name)

    :ok = stop_supervised(DETSStore)
    start_store(ctx)
    assert DETSStore.tasks(name) == [Map.put(task, :name, "start_task")]
  end

  for kind <- [:auth_failure, :request] do
    test "saves each #{kind}, and drops the oldest from the file too", %{name: name} = ctx do
      start_store(ctx, max_entries: 3)
      record = &(:ok = DETSStore.record(name, %{kind: unquote(kind), at: &1}))
      Enum.each(1..3, record)
      save(name)
      Enum.each(4..5, record)
      :ok = stop_supervised(DETSStore)

      start_store(ctx, max_entries: 3)
      assert Enum.map(DETSStore.list(name, kind: unquote(kind)), & &1.at) == [5, 4, 3]
      assert :dets.info(name, :size) == 3

      record.(6)
      assert Enum.map(DETSStore.list(name, kind: unquote(kind)), & &1.at) == [6, 5, 4]
    end
  end

  test "saves an elicitation that was asked again since the last save", %{name: name} = ctx do
    start_store(ctx)

    for at <- 1..2 do
      :ok = DETSStore.record_elicitation(name, %{id: "e1", requested_at: at, expires_at: nil})
      if at == 1, do: save(name)
    end

    :ok = stop_supervised(DETSStore)
    start_store(ctx)
    assert [%{requested_at: 2}] = DETSStore.elicitations(name)
  end

  # A read-only file fails every write, as a full disk does.
  defp make_file_read_only(%{name: name, path: path}) do
    :sys.replace_state(name, fn state ->
      :ok = :dets.close(name)
      {:ok, ^name} = :dets.open_file(name, file: String.to_charlist(path), access: :read)
      state
    end)
  end

  test "logs a failed save and keeps entries in memory", %{name: name} = ctx do
    start_store(ctx)
    make_file_read_only(ctx)
    record_all(name, 1..1)

    assert capture_log(fn -> save(name) end) =~ "can't save to #{ctx.path}"

    record_all(name, 2..2)
    assert recorded_at(name) == [2, 1]
  end

  test "logs when the save fails as it stops", %{name: name} = ctx do
    start_store(ctx)
    make_file_read_only(ctx)
    record_all(name, 1..1)

    assert capture_log(fn -> stop_supervised(DETSStore) end) =~ "can't save to #{ctx.path}"
  end

  test "applies a lower bound to the entries it reopens", %{name: name} = ctx do
    start_store(ctx, max_entries: 5)
    record_all(name, 1..5)
    :ok = stop_supervised(DETSStore)

    start_store(ctx, max_entries: 2)
    assert recorded_at(name) == [5, 4]
    save(name)
    assert :dets.info(name, :size) == 2
  end

  test "keeps the file private to the application's user", ctx do
    start_store(ctx)
    assert mode(ctx.path) == 0o600
  end

  test "creates a folder only the application's user can enter", ctx do
    start_store(ctx)
    assert mode(Path.dirname(ctx.path)) == 0o700

    :ok = stop_supervised(DETSStore)
    refute capture_log(fn -> start_store(ctx) end) =~ "#{Path.dirname(ctx.path)} is open"
  end

  test "creates a private folder for a path with dots in it", %{tmp_dir: tmp_dir} = ctx do
    start_store(ctx, path: Path.join(tmp_dir, "dots/missing/../history.dets"))

    assert mode(Path.join(tmp_dir, "dots")) == 0o700
    assert mode(Path.join(tmp_dir, "dots/history.dets")) == 0o600
  end

  @tag :capture_log
  test "repairs its file in that folder", %{name: name, path: path} = ctx do
    start_store(ctx)
    record_all(name, 1..3)
    :ok = stop_supervised(DETSStore)
    mark_not_closed(path)
    %{inode: inode} = File.stat!(path)

    start_store(ctx)

    # A repair replaces the file with its temporary one.
    assert File.stat!(path).inode != inode
    assert recorded_at(name) == [3, 2, 1]
    assert mode(Path.dirname(path)) == 0o700
    assert mode(path) == 0o600
  end

  test "warns about a folder that others can enter, and keeps its mode", ctx do
    folder = Path.dirname(ctx.path)
    File.mkdir!(folder)
    File.chmod!(folder, 0o755)

    log = capture_log(fn -> start_store(ctx) end)

    assert log =~ "#{folder} is open to other users (mode 755)"
    assert log =~ "history.dets"
    assert mode(folder) == 0o755
    assert mode(ctx.path) == 0o600
  end

  @tag :capture_log
  test "doesn't start when a file is in its folder's place", ctx do
    File.write!(Path.dirname(ctx.path), "")

    assert {:error, {{:history_file, path, :enotdir}, _child}} =
             start_supervised({DETSStore, name: ctx.name, path: ctx.path})

    assert path == ctx.path
  end

  @tag :capture_log
  test "doesn't start on a file that isn't its own, or change it", ctx do
    File.mkdir_p!(Path.dirname(ctx.path))
    File.write!(ctx.path, "not a history")

    assert {:error, {{:history_file, path, {:not_a_dets_file, _}}, _child}} =
             start_supervised({DETSStore, name: ctx.name, path: ctx.path})

    assert path == ctx.path
    assert File.read!(ctx.path) == "not a history"
  end
end
