defmodule Phantom.History.DETSStoreTest do
  use ExUnit.Case, async: true

  alias Phantom.History.DETSStore

  @moduletag :tmp_dir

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

  test "reopens its file after its process is killed", %{name: name} = ctx do
    pid = start_store(ctx)
    record_all(name, 1..3)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    :ok = stop_supervised(DETSStore)

    start_store(ctx)
    assert recorded_at(name) == [3, 2, 1]
  end

  test "drops the oldest entries from the file too", %{name: name} = ctx do
    start_store(ctx, max_entries: 5)
    record_all(name, 1..10)
    assert :dets.info(name, :size) == 5

    :ok = DETSStore.trim(name, 2)
    assert :dets.info(name, :size) == 2
  end

  test "applies a lower bound to the entries it reopens", %{name: name} = ctx do
    start_store(ctx, max_entries: 5)
    record_all(name, 1..5)
    :ok = stop_supervised(DETSStore)

    start_store(ctx, max_entries: 2)
    assert recorded_at(name) == [5, 4]
    assert :dets.info(name, :size) == 2
  end

  test "keeps the file private to the application's user", ctx do
    start_store(ctx)
    assert Bitwise.band(File.stat!(ctx.path).mode, 0o777) == 0o600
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
