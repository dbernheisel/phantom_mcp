defmodule Phantom.Dashboard.SupervisorTreeTest do
  use ExUnit.Case, async: true

  alias Phantom.Dashboard.SupervisorTree

  # A row as Phantom.Tools.Runtime.supervisors/2 returns it.
  defp row(depth, id, fields \\ []) do
    Map.merge(
      %{
        supervisor: "MyApp.Supervisor",
        depth: depth,
        id: id,
        pid: "#PID<0.1.0>",
        status: "running",
        type: "worker",
        module: nil,
        linked_to: nil,
        error: nil
      },
      Map.new(fields)
    )
  end

  defp linked(depth, pid), do: row(depth, nil, pid: pid, type: "linked", linked_to: "#PID<0.1.0>")

  defp example do
    [
      row(0, "MyApp.Repo", type: "supervisor"),
      row(1, "Pool"),
      row(0, "MyApp.Importer"),
      linked(1, "#PID<0.931.0>"),
      linked(1, "#PID<0.932.0>"),
      row(0, "MyApp.Mailer", pid: nil, status: "restarting")
    ]
  end

  test "lists the top supervisor, then every child under its own" do
    rows = example() |> SupervisorTree.build(6) |> SupervisorTree.rows()

    assert Enum.map(rows, &{&1.level, &1.name, &1.kind, &1.children}) == [
             {0, "MyApp.Supervisor", "supervisor", "3"},
             {1, "MyApp.Repo", "supervisor", "1"},
             {2, "Pool", "worker", nil},
             {1, "MyApp.Importer", "worker", nil},
             {2, "#PID<0.931.0>", "linked", nil},
             {2, "#PID<0.932.0>", "linked", nil},
             {1, "MyApp.Mailer", "worker", nil}
           ]
  end

  test "counts at least the children read when the rows were cut" do
    rows = [row(0, "First", type: "supervisor"), row(1, "a"), row(0, "Last", type: "supervisor")]
    rows = (rows ++ [row(1, "b")]) |> SupervisorTree.build(90) |> SupervisorTree.rows()

    assert for(%{kind: "supervisor"} = row <- rows, do: {row.name, row.children}) ==
             [{"MyApp.Supervisor", "2+"}, {"First", "1"}, {"Last", "1+"}]
  end

  test "names a child without an ID by its pid and module, and says why one wasn't listed" do
    rows = [
      row(0, ":undefined", pid: "#PID<21234.7.0>", module: "MyApp.Upload"),
      row(0, nil, pid: nil, type: nil, error: "timed out listing children")
    ]

    assert [_top, upload, failed] = rows |> SupervisorTree.build(2) |> SupervisorTree.rows()
    assert %{name: "#PID<0.7.0>", module: "MyApp.Upload"} = upload
    assert %{name: nil, error: "timed out listing children"} = failed
  end

  test "names a labeled child by its label, with its ID or its pid in parentheses" do
    rows = [
      row(0, "MyApp.Importer", label: "{:import_job, 42}", module: "MyApp.Importer"),
      row(0, ":undefined",
        pid: "#PID<21234.7.0>",
        label: "{:import_job, 42}",
        module: "MyApp.Upload"
      )
    ]

    tree = SupervisorTree.build(rows, 2)
    names = ["{:import_job, 42} (MyApp.Importer)", "{:import_job, 42} (#PID<0.7.0>)"]
    assert [_top, importer, upload] = SupervisorTree.rows(tree)
    assert [importer.name, upload.name] == names
    # A module that the name already has isn't said again.
    assert [importer.module, upload.module] == [nil, "MyApp.Upload"]

    {[_top, importer, upload], _edges, 3} = SupervisorTree.map(tree)
    assert importer.lines == ["{:import_job, 42}", "(MyApp.Importer)"]
    assert upload.lines == ["{:import_job, 42}", "(#PID<0.7.0>)"]
  end

  test "each process has what opens it on its own node, and one that doesn't run has nothing" do
    rows = [
      row(0, "MyApp.Repo", pid: "#PID<21234.7.0>"),
      row(0, "MyApp.Mailer", pid: nil, status: "restarting")
    ]

    tree = SupervisorTree.build(rows, 2)
    refs = ["MyApp.Supervisor", "#PID<0.7.0>", nil]
    assert tree |> SupervisorTree.rows() |> Enum.map(& &1.ref) == refs

    {boxes, _edges, 3} = SupervisorTree.map(tree)
    assert Enum.map(boxes, & &1.ref) == refs
  end

  test "an application without a tree has none" do
    assert SupervisorTree.build([], 0) == nil
  end

  test "counts who runs and who is restarting, at any depth" do
    assert example() |> SupervisorTree.build(6) |> SupervisorTree.health() ==
             %{running: 3, restarting: 1}
  end

  test "the map groups the linked and marks who is restarting" do
    {boxes, edges, 6} = example() |> SupervisorTree.build(6) |> SupervisorTree.map()

    assert Enum.map(boxes, & &1.lines) == [
             ["MyApp.Supervisor"],
             ["MyApp.Repo"],
             ["MyApp.Importer"],
             ["MyApp.Mailer", "restarting"],
             ["Pool"],
             ["Linked, not supervised", "2 processes"]
           ]

    assert for(%{level: :warn, lines: [name | _]} <- boxes, do: name) == ["MyApp.Mailer"]
    assert Enum.count(edges, &match?({_, :supervises, _}, &1)) == 4
    assert Enum.count(edges, &match?({_, :linked_only, _}, &1)) == 1
  end

  test "the map counts many children in place of drawing them, and who restarts among them" do
    uploads = for number <- 1..47, do: row(1, "upload #{number}")
    restarting = row(1, "upload 48", pid: nil, status: "restarting")
    rows = [row(0, "MyApp.Uploads", type: "supervisor") | uploads] ++ [restarting]
    {boxes, _edges, 2} = rows |> SupervisorTree.build(49) |> SupervisorTree.map()

    assert [_top, %{lines: ["MyApp.Uploads", "48 children", "1 restarting"], level: :warn}] =
             boxes
  end

  test "the map stops at a number of boxes, those nearest the top first" do
    rows = Enum.flat_map(1..50, &[row(0, "s#{&1}", type: "supervisor"), row(1, "w#{&1}")])
    {boxes, edges, 101} = rows |> SupervisorTree.build(100) |> SupervisorTree.map()

    assert length(boxes) == 60
    assert Enum.count(boxes, &match?(%{lines: ["s" <> _]}, &1)) == 50
    drawn = MapSet.new(boxes, & &1.id)
    assert Enum.all?(edges, fn {from, _kind, to} -> from in drawn and to in drawn end)
  end
end
