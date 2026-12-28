defmodule Phantom.Dashboard.FindingsTest do
  # The rules, over what Phantom.Tools.Runtime returns for each node.
  use ExUnit.Case, async: true

  alias Phantom.Dashboard.Findings

  @gb 1024 ** 3

  defp result(rows, fields \\ %{}) do
    Map.merge(
      %{rows: rows, total: length(rows), truncated: false, notes: [], errors: []},
      Map.new(fields)
    )
  end

  defp memory(fields) do
    result([
      Map.merge(
        %{
          memory: %{total: @gb},
          atom_count: 1,
          atom_limit: 100,
          process_count: 1,
          process_limit: 100,
          port_count: 1,
          port_limit: 100,
          ets_count: 1,
          ets_limit: 100,
          cpu_run_queue: 0
        },
        Map.new(fields)
      )
    ])
  end

  defp process(waiting, fields \\ %{}) do
    Map.merge(
      %{
        registered_name: "MyApp.Pricing",
        initial_call: "MyApp.Pricing.init/1",
        pid: "#PID<0.7.0>",
        message_queue_len: waiting
      },
      Map.new(fields)
    )
  end

  defp child(fields) do
    Map.merge(
      %{
        id: "MyApp.Mailer",
        pid: nil,
        module: "MyApp.Mailer",
        application: "my_app",
        type: "worker",
        status: "running",
        error: nil
      },
      Map.new(fields)
    )
  end

  defp pool(fields) do
    Map.merge(
      %{
        name: nil,
        supervisor: "MyApp.Repo",
        pool: "#PID<0.9.0>",
        connections: 10,
        in_use: 0,
        waiting: 0
      },
      Map.new(fields)
    )
  end

  defp error(fields) do
    Map.merge(
      %{
        why: "FunctionClauseError",
        where: "lib/billing.ex:7: Billing.charge/2",
        who: "MyApp.Billing",
        count: 7
      },
      Map.new(fields)
    )
  end

  # A node with nothing worth a look, but for `reads`.
  defp node_with(reads \\ []) do
    Map.merge(
      %{
        memory: memory([]),
        processes: result([process(99)]),
        supervisors: result([child([])]),
        pools: result([pool([])]),
        os: result([%{cpu_count: 8}]),
        errors: result([])
      },
      Map.new(reads)
    )
  end

  defp silent(error) do
    Map.new(node_with(), fn {read, _result} ->
      {read, result([], errors: [%{node: "a", error: error}])}
    end)
  end

  defp findings(reads), do: Findings.all([{"a", node_with(reads)}])

  defp text(finding) do
    Enum.map_join(finding.text, fn
      {:code, text} -> text
      text -> text
    end)
  end

  test "finds nothing on nodes that are fine" do
    assert Findings.all([{"a", node_with()}, {"b", node_with()}]) == []
  end

  describe "a node that doesn't answer" do
    test "is Act now" do
      for error <- ["timeout", "noconnection", "not connected"] do
        assert [%{level: :hot, node: "a", page: "overview"} = finding] =
                 Findings.all([{"a", silent(error)}, {"b", node_with()}])

        assert text(finding) == "a doesn't answer"
      end
    end

    test "isn't one that answers without phantom_mcp, or answers some of the reads" do
      undefined = "** (UndefinedFunctionError) function Phantom.Tools"
      assert Findings.all([{"a", silent(undefined)}]) == []

      timed_out = result([], errors: [%{node: "a", error: "timeout"}])
      assert findings(supervisors: timed_out) == []
    end
  end

  describe "messages waiting" do
    test "are Act now from 1,000 and Soon from 100" do
      for {waiting, level} <- [{100, :warn}, {999, :warn}, {1_000, :hot}, {2_120, :hot}] do
        assert [%{level: ^level}] = findings(processes: result([process(waiting)]))
      end

      assert findings(processes: result([process(99)])) == []
    end

    test "name the process and open it" do
      assert [named, unnamed] =
               findings(
                 processes:
                   result([
                     process(2_120),
                     process(1_000, registered_name: nil, pid: "#PID<2123.7.0>")
                   ])
               )

      assert text(named) == "2,120 messages are waiting for MyApp.Pricing"
      assert %{page: "processes", process: "MyApp.Pricing", open: "Open the process"} = named
      # As its own node writes it.
      assert %{process: "#PID<0.7.0>"} = unnamed
    end

    test "name a process by its label first" do
      assert [named, unnamed] =
               findings(
                 processes:
                   result([
                     process(2_120, label: "{:import_job, 42}"),
                     process(1_000,
                       label: "{:import_job, 42}",
                       registered_name: nil,
                       pid: "#PID<2123.7.0>"
                     )
                   ])
               )

      assert text(named) =~ "waiting for {:import_job, 42} (MyApp.Pricing)"
      assert text(unnamed) =~ "waiting for {:import_job, 42} (#PID<0.7.0>)"
    end
  end

  describe "limits" do
    test "are Act now from 95% and Soon from 80%" do
      for {kind, name, page} <- [
            {"atom", "Atoms", "overview"},
            {"process", "Processes", "processes"},
            {"port", "Ports", "ports"},
            {"ets", "ETS tables", "ets"}
          ] do
        at = fn count, limit ->
          memory = memory([{:"#{kind}_count", count}, {:"#{kind}_limit", limit}])
          findings(memory: memory)
        end

        assert at.(79, 100) == []
        assert at.(7_999, 10_000) == []
        assert [%{level: :warn, page: ^page} = finding] = at.(80, 100)
        assert text(finding) == "#{name} are at 80% of their limit, 80 of 100"
        assert [%{level: :warn}] = at.(94, 100)
        assert [%{level: :warn} = finding] = at.(9_499, 10_000)
        assert text(finding) == "#{name} are at 94% of their limit, 9,499 of 10,000"
        assert [%{level: :hot}] = at.(95, 100)
      end
    end
  end

  test "a restarting process is Soon, and one that runs or was only linked isn't" do
    assert [%{level: :warn, page: "supervisors"} = finding] =
             findings(supervisors: result([child([]), child(status: "restarting")]))

    assert text(finding) == "MyApp.Mailer is restarting in my_app"

    assert [finding] =
             findings(supervisors: result([child(id: ":undefined", status: "restarting")]))

    assert text(finding) =~ "MyApp.Mailer is restarting"
    assert findings(supervisors: result([child(status: "undefined")])) == []
  end

  test "anyone who waits for a database connection is Soon" do
    assert [%{level: :warn, page: "db-pool"} = finding] =
             findings(pools: result([pool(in_use: 10, waiting: 41)]))

    assert text(finding) == "All 10 connections of MyApp.Repo are in use and 41 callers wait"

    assert [finding] = findings(pools: result([pool(in_use: 9, waiting: 1)]))
    assert text(finding) == "1 caller waits for a connection of MyApp.Repo, with 9 of 10 in use"

    assert findings(pools: result([pool(in_use: 10)])) == []
  end

  test "more processes waiting for a CPU than twice the CPUs is Soon" do
    queue = fn waiting -> findings(memory: memory(cpu_run_queue: waiting)) end

    assert queue.(16) == []
    assert [%{level: :warn, page: "overview"} = finding] = queue.(17)
    assert text(finding) == "17 processes wait for a CPU, and the node has 8"
  end

  test "the CPU rule needs the node's CPU count" do
    for os <- [result([]), result([%{cpu_count: nil}])],
        do: assert(findings(memory: memory(cpu_run_queue: 1_000), os: os) == [])
  end

  test "more than twice the memory of the next highest node is To know" do
    using = fn bytes -> node_with(memory: memory(memory: %{total: bytes})) end

    assert [%{level: nil, node: "b", page: "overview"} = finding] =
             Findings.all([{"a", using.(@gb)}, {"b", using.(2 * @gb + 1)}, {"c", using.(5)}])

    assert text(finding) ==
             "b uses 2.0 GB of memory, more than twice the next highest, 1.0 GB on a"

    assert Findings.all([{"a", using.(@gb)}, {"b", using.(2 * @gb)}]) == []
    assert Findings.all([{"a", using.(@gb)}]) == []
  end

  test "a kind of error logged is To know" do
    assert [%{level: nil, page: "errors"} = finding] = findings(errors: result([error([])]))

    assert text(finding) ==
             "FunctionClauseError happened 7 times in lib/billing.ex:7: Billing.charge/2"

    assert [finding] = findings(errors: result([error(count: 1, where: nil)]))
    assert text(finding) == "FunctionClauseError happened once"

    # What the runtime calls one logged without a crash.
    logged = error(why: "logged (message not kept)", where: "MyApp.run/0")
    assert [finding] = findings(errors: result([logged]))
    assert text(finding) == "An error was logged 7 times in MyApp.run/0"
  end

  test "the worst come first" do
    reads = [
      errors: result([error([])]),
      processes: result([process(1_000), process(100)]),
      memory: memory(ets_count: 95, atom_count: 80)
    ]

    assert [:hot, :hot, :hot, :warn, :warn, nil] =
             [{"a", node_with(reads)}, {"b", silent("timeout")}]
             |> Findings.all()
             |> Enum.map(& &1.level)
  end

  describe "what was checked" do
    defp checked(readings, picked \\ "all") do
      found = for found <- Findings.all(readings), picked in ["all", found.node], do: found
      Findings.checked(readings, found, picked)
    end

    test "names everything when nothing was found" do
      assert checked([{"a", node_with()}, {"b", node_with()}]) == %{
               fine:
                 "Nothing found. Every node answered. Message queues, supervised processes, " <>
                   "database connections, CPU queues, memory, and the atom, process, port and " <>
                   "ETS limits are fine. No errors were logged.",
               unchecked: []
             }
    end

    test "leaves out what was found" do
      reads = [
        processes: result([process(100)]),
        supervisors: result([child(status: "restarting")]),
        pools: result([pool(waiting: 1)]),
        memory: memory(atom_count: 80),
        errors: result([error([])])
      ]

      assert checked([{"a", node_with(reads)}, {"b", node_with()}]).fine ==
               "Nothing else found. Every node answered. CPU queues, memory, and the process, " <>
                 "port and ETS limits are fine."
    end

    test "doesn't say that every node answered when one didn't" do
      assert %{fine: fine, unchecked: []} =
               checked([{"a", node_with()}, {"b", node_with()}, {"c", silent("timeout")}])

      assert fine =~ ~r/^Nothing else found\. Message queues/
      assert checked([{"a", silent("timeout")}]) == %{fine: "Nothing else found.", unchecked: []}
    end

    test "says what a node lacks to be checked, and calls none of it fine" do
      no_buffer = result([], notes: ["No ErrorBuffer runs on a"])
      reads = [os: result([]), pools: result([]), errors: no_buffer]

      assert %{fine: fine, unchecked: unchecked} = checked([{"a", node_with(reads)}])

      for area <- ["CPU queues", "database", "emory", "errors"], do: refute(fine =~ area)

      assert unchecked == [
               "Database connections weren't checked: no connection pool runs.",
               "CPU queues weren't checked: os_mon isn't running. Add :os_mon to " <>
                 "extra_applications in mix.exs.",
               "Memory wasn't compared: no other node's memory was read.",
               "Errors weren't checked: no ErrorBuffer keeps them. Add " <>
                 "Phantom.Tools.Runtime.ErrorBuffer to your supervision tree."
             ]
    end

    test "says so when the application doesn't have DBConnection" do
      reads = Map.delete(node_with(), :pools)

      assert %{fine: fine, unchecked: [unchecked]} = checked([{"a", reads}, {"b", reads}])
      refute fine =~ "database"

      assert unchecked ==
               "Database connections weren't checked: this application doesn't have DBConnection."
    end

    test "names the nodes when the others were checked" do
      readings = [{"a", node_with()}, {"b", node_with(os: result([]))}]

      assert %{fine: fine, unchecked: ["CPU queues weren't checked on b: os_mon" <> _]} =
               checked(readings)

      assert fine =~ "CPU queues"
    end

    test "says what couldn't be read" do
      timed_out = result([], errors: [%{node: "a", error: "timeout"}])

      assert %{fine: fine, unchecked: ["Supervised processes weren't checked on b: timeout."]} =
               checked([{"a", node_with()}, {"b", node_with(supervisors: timed_out)}])

      assert fine =~ "Every node answered"

      assert %{unchecked: ["c couldn't be read: ** (UndefinedFunctionError)"]} =
               checked([
                 {"a", node_with()},
                 {"b", node_with()},
                 {"c", silent("** (UndefinedFunctionError)")}
               ])
    end

    test "is about the node picked, whose memory is compared with the others'" do
      readings = [{"a", node_with()}, {"b", node_with()}]

      assert checked(readings, "b") == %{
               fine:
                 "Nothing found on b, which answered. Message queues, supervised processes, " <>
                   "database connections, CPU queues, memory, and the atom, process, port and " <>
                   "ETS limits are fine. No errors were logged.",
               unchecked: []
             }

      with_stopped = readings ++ [{"c", silent("timeout")}]
      assert checked(with_stopped, "b") == checked(readings, "b")

      assert checked(with_stopped, "c") ==
               %{fine: "Nothing else found on c.", unchecked: []}

      # Its finding compares it with the other, so it was compared.
      using = &node_with(memory: memory(memory: %{total: &1}))
      assert %{fine: fine, unchecked: []} = checked([{"a", using.(1)}, {"b", using.(3)}], "b")
      assert fine =~ "Nothing else found on b, which answered."
    end

    test "says that the limits weren't when the memory read failed, and why no memory was compared" do
      timed_out = result([], errors: [%{node: "b", error: "timeout"}])
      readings = [{"a", node_with()}, {"b", node_with(memory: timed_out)}]
      assert %{fine: fine, unchecked: unchecked} = checked(readings)

      assert fine =~ "the atom, process, port and ETS limits are fine"

      assert unchecked == [
               "CPU queues weren't checked on b: timeout.",
               "Memory wasn't compared on a: no other node's memory was read.",
               "Memory wasn't checked on b: timeout.",
               "Limits weren't checked on b: timeout."
             ]

      refute checked(readings, "b").fine =~ "limits"
    end

    test "says when the runtime looked at some only, and doesn't call them fine" do
      capped = fn rows, what -> result(rows, notes: ["Looked at the first 20 #{what} only."]) end

      reads = [
        processes: capped.([process(5)], "processes"),
        supervisors: capped.([child([])], "children"),
        pools: capped.([pool([])], "tables")
      ]

      sentences = [
        "Message queues weren't all checked on b. Looked at the first 20 processes only.",
        "Supervised processes weren't all checked on b. Looked at the first 20 children only.",
        "Database connections weren't all checked on b. Looked at the first 20 tables only."
      ]

      assert %{fine: fine, unchecked: ^sentences} =
               checked([{"a", node_with()}, {"b", node_with(reads)}])

      assert fine =~ "Message queues, supervised processes, database connections"

      assert %{fine: fine, unchecked: ^sentences} =
               checked([{"a", node_with()}, {"b", node_with(reads)}], "b")

      assert fine =~ "CPU queues, memory, and"
      for area <- ["essage queues", "supervised", "atabase"], do: refute(fine =~ area)

      # A pool can be past those looked at.
      assert ["Database connections weren't all checked on b. Looked at" <> _] =
               checked(
                 [{"a", node_with()}, {"b", node_with(pools: capped.([], "tables"))}],
                 "b"
               ).unchecked
    end

    test "says when the buffer dropped errors" do
      note = "b logged 900 errors; the buffer keeps the latest 500."
      errors = result([error([])], notes: [note])

      assert checked([{"a", node_with()}, {"b", node_with(errors: errors)}]).unchecked == [note]
    end

    test "says when there was more than it could list or look at" do
      processes = result([process(200), process(100)], total: 5_000, truncated: true)

      supervisors =
        result([child([]), child(status: nil, error: "timeout")], total: 9_000, truncated: true)

      errors = result([error([])], total: 120, truncated: true)

      readings = [
        {"a", node_with()},
        {"b", node_with(processes: processes, supervisors: supervisors, errors: errors)}
      ]

      assert checked(readings).unchecked == [
               "More processes on b can have messages waiting than the 2 listed.",
               "Only the first 2 of 9,000 supervised processes on b were checked.",
               "1 supervisor on b didn't list its children.",
               "Only the latest 1 of 120 kinds of errors on b are listed."
             ]

      # The busiest that aren't listed have fewer than 100.
      enough = result([process(200), process(99)], total: 5_000, truncated: true)
      assert checked([{"a", node_with()}, {"b", node_with(processes: enough)}]).unchecked == []
    end
  end
end
