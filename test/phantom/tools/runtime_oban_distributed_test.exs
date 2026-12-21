defmodule Phantom.Tools.RuntimeObanDistributedTest do
  use Phantom.Test.NodeCase

  alias Phantom.Test.ObanRepo

  defmodule Router do
    use Phantom.Router, name: "RuntimeObanDistributed", vsn: "1.0"

    mount_runtime_tools only: [:runtime_oban]
  end

  import Phantom.Test

  @node1 "node1@127.0.0.1"
  @node2 "node2@127.0.0.1"

  setup do
    Phantom.Test.start(router: Router)
    {:ok, session: build_session(Router)}
  end

  defp oban(session, args) do
    %{structuredContent: content} =
      call_tool(session, :runtime_oban, args, timeout: to_timeout(second: 10))

    content
  end

  @tag :tmp_dir
  test "nodes that share a database return its jobs once, and each its own producers",
       %{session: session, tmp_dir: tmp_dir} do
    repo = [database: Path.join(tmp_dir, "oban.db"), pool_size: 1, log: false]

    instance = fn queue ->
      [
        repo: ObanRepo,
        engine: Oban.Engines.Lite,
        queues: [{queue, 1}],
        stage_interval: :infinity
      ]
    end

    start_supervised!({ObanRepo, repo})
    ObanRepo.migrate!()
    start_supervised!({Oban, instance.(:here)})

    node1 = String.to_atom(@node1)
    there = :erpc.call(node1, ObanRepo, :start_held, [repo, [instance.(:there)]])
    on_exit(fn -> ObanRepo.stop_held(there) end)

    job =
      ObanRepo.insert!(%Oban.Job{
        worker: "W",
        queue: "q",
        args: %{},
        state: "retryable",
        priority: 0
      })

    id = job.id

    assert %{rows: [%{id: ^id}], errors: []} =
             oban(session, %{show: "retrying", nodes: ["all"]})

    assert %{rows: rows, errors: []} = oban(session, %{show: "queues", nodes: ["all"]})
    queues = Enum.sort(for row <- rows, do: {row.node, row.queue, row.producer_count})

    assert queues ==
             Enum.sort([
               {to_string(node()), "here", 1},
               {to_string(node()), "q", 0},
               {@node1, "there", 1},
               {@node1, "q", 0}
             ])
  end

  @tag :tmp_dir
  test "keeps the answer of the node that runs a job", %{session: session, tmp_dir: tmp_dir} do
    repo = [database: Path.join(tmp_dir, "oban.db"), pool_size: 1, log: false]
    oban = [repo: ObanRepo, engine: Oban.Engines.Lite, stage_interval: :infinity]

    start_supervised!({ObanRepo, repo})
    ObanRepo.migrate!()
    start_supervised!({Oban, [queues: [here: 1]] ++ oban})

    {:ok, job} = Oban.insert(Phantom.Test.ObanWorkers.Blocking.new(%{}, queue: :there))
    node1 = String.to_atom(@node1)

    there =
      :erpc.call(node1, ObanRepo, :start_held, [
        repo,
        [[queues: [there: 1], shutdown_grace_period: 10] ++ oban]
      ])

    on_exit(fn -> ObanRepo.stop_held(there) end)

    # Each time, since a producer misses what's sent before it listens.
    await_replicated(fn ->
      :erpc.call(node1, Oban.Notifier, :notify, [Oban, :insert, %{queue: "there"}])
      job.id in :erpc.call(node1, Oban, :check_queue, [[queue: :there]]).running
    end)

    old = DateTime.add(DateTime.utc_now(), -3600)
    job |> ObanRepo.reload!() |> Ecto.Changeset.change(attempted_at: old) |> ObanRepo.update!()

    for nodes <- [["all"], [@node1], [to_string(node()), @node1]] do
      assert %{rows: [row]} = oban(session, %{show: "stuck", nodes: nodes})
      assert row.holder == "running"
      refute Map.has_key?(row, :taken_here)
    end
  end

  @tag :tmp_dir
  test "with Met, sees a job that another instance runs on another node",
       %{session: session, tmp_dir: tmp_dir} do
    repo = [database: Path.join(tmp_dir, "oban.db"), pool_size: 1, log: false]
    other = Oban.Other

    oban = [
      repo: ObanRepo,
      engine: Oban.Engines.Lite,
      stage_interval: :infinity,
      shutdown_grace_period: 10
    ]

    start_supervised!({ObanRepo, repo})
    ObanRepo.migrate!()
    start_supervised!({Oban, [queues: [here: 1]] ++ oban})
    start_supervised!({Oban.Met, conf: Oban.config()})

    # Both have the queue, but only the other instance takes jobs from it. Met
    # starts with them there: only this node's config turns that off.
    node1 = String.to_atom(@node1)

    there =
      :erpc.call(node1, ObanRepo, :start_held, [
        repo,
        [
          [queues: [work: [limit: 1, paused: true]]] ++ oban,
          [name: other, queues: [work: 1]] ++ oban
        ]
      ])

    on_exit(fn -> ObanRepo.stop_held(there) end)

    {:ok, job} = Oban.insert(Phantom.Test.ObanWorkers.Blocking.new(%{}, queue: :work))

    await_replicated(fn ->
      :erpc.call(node1, Oban.Notifier, :notify, [other, :insert, %{queue: "work"}])
      checks = Oban.Met.checks()

      Enum.any?(checks, &(&1["name"] == "Oban" and &1["queue"] == "work")) and
        Enum.any?(checks, &(&1["name"] == "Oban.Other" and job.id in &1["running"]))
    end)

    old = DateTime.add(DateTime.utc_now(), -3600)
    job |> ObanRepo.reload!() |> Ecto.Changeset.change(attempted_at: old) |> ObanRepo.update!()

    assert %{rows: [%{attempted_by: @node1, holder: "running"}]} =
             oban(session, %{show: "stuck", nodes: [to_string(node())]})
  end

  test "a node whose Phantom was compiled without Ecto says so", %{session: session} do
    node2 = String.to_atom(@node2)
    query = Phantom.Tools.Runtime.ObanQuery
    path = :erpc.call(node2, :code, :which, [query]) |> Path.dirname() |> String.to_charlist()

    # Loads the tool's other modules there, which share the path.
    assert %{notes: ["No Oban instance" <> _]} = oban(session, %{show: "queues", nodes: [@node2]})

    true = :erpc.call(node2, :code, :del_path, [path])
    on_exit(fn -> true = :erpc.call(node2, :code, :add_patha, [path]) end)
    :erpc.call(node2, :code, :delete, [query])
    :erpc.call(node2, :code, :purge, [query])

    assert %{rows: [], errors: [], notes: [note]} =
             oban(session, %{show: "queues", nodes: [@node2]})

    assert note =~ "Phantom was compiled without Ecto on #{@node2}."
  end

  test "a node without Oban says so", %{session: session} do
    node2 = String.to_atom(@node2)
    path = :erpc.call(node2, :code, :which, [Oban]) |> Path.dirname() |> String.to_charlist()

    true = :erpc.call(node2, :code, :del_path, [path])
    :erpc.call(node2, :code, :delete, [Oban])
    :erpc.call(node2, :code, :purge, [Oban])

    on_exit(fn -> true = :erpc.call(node2, :code, :add_patha, [path]) end)
    refute :erpc.call(node2, Code, :ensure_loaded?, [Oban])

    for show <- ~w[queues stuck retrying discarded scheduled unique] do
      assert %{rows: [], errors: [], notes: [note]} =
               oban(session, %{show: show, nodes: [@node2]})

      assert note == "Oban isn't loaded on #{@node2}."
    end
  end
end
