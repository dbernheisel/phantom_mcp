defmodule Phantom.Dashboard.HistoryTest do
  # Uses the application's own history and changes its environment.
  use ExUnit.Case, async: false

  alias Phantom.Dashboard.History

  setup do
    History.trim(0)

    on_exit(fn ->
      Application.delete_env(:phantom_mcp_dashboard, :history)
      History.trim(0)
    end)
  end

  test "keeps 1,000 entries in ETS without configuration" do
    for at <- 1..1_001, do: :ok = History.record(%{at: at, method: "ping"})

    assert [%{at: 1_001} | _] = entries = History.list()
    assert length(entries) == 1_000
    assert History.counts() == %{{"ping", nil} => 1_000}
    assert History.list(since: 1_001) == [%{at: 1_001, method: "ping"}]
  end

  @tag :tmp_dir
  test "`config :phantom_mcp_dashboard, :history` picks the store and its options", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join([tmp_dir, "new", "history.dets"])
    config = [store: History.DETSStore, path: path, max_entries: 2]
    Application.put_env(:phantom_mcp_dashboard, :history, config)

    :ok = Supervisor.terminate_child(Phantom.Dashboard.Supervisor, History)

    on_exit(fn ->
      {:ok, _pid} = Supervisor.restart_child(Phantom.Dashboard.Supervisor, History)
    end)

    start_supervised!({History, config})
    for at <- 1..3, do: :ok = History.record(%{at: at, method: "ping"})

    assert [%{at: 3}, %{at: 2}] = History.list()
    assert File.exists?(path)
  end

  test "refuses an option its store doesn't have" do
    %{start: {module, function, args}} = History.child_spec(path: "history.dets")
    assert_raise ArgumentError, ~r/:path/, fn -> apply(module, function, args) end
  end
end
