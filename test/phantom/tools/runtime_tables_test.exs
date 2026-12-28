defmodule Phantom.Tools.RuntimeTablesTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime

  @moduletag :tmp_dir

  @secret "s3cr3t in a table"
  @timed_out "timed out reading the table"

  defmodule Router do
    use Phantom.Router, name: "RuntimeTables", vsn: "1.0"

    mount_runtime_tools only: [:runtime_ets]
  end

  import Phantom.Test

  # Holds a DETS table open, as its user does.
  defp open_dets(name, tmp_dir, opts \\ []) do
    file = Path.join(tmp_dir, "#{:erlang.phash2(name)}.dets")
    {:ok, ^name} = :dets.open_file(name, [file: String.to_charlist(file)] ++ opts)
    on_exit(fn -> File.rm(file) end)
    name
  end

  # Its process then keeps every request, and answers none.
  defp block_dets(name) do
    server = :dets.info(name, :owner)
    :ok = :sys.suspend(server)
    on_exit(fn -> :sys.resume(server) end)
  end

  defp tables(kind, args, opts \\ []) do
    {:ok, result} = args |> Map.put("kind", kind) |> Runtime.ets(opts)
    result
  end

  # A VM that no other test sees, so it can stop and lose Mnesia.
  defp start_vm(tmp_dir) do
    {:ok, vm, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    :ok = call(vm, :logger, :set_primary_config, [:level, :none])
    :ok = call(vm, Application, :put_env, [:mnesia, :dir, String.to_charlist(tmp_dir)])
    vm
  end

  defp call(vm, module, function, args), do: :peer.call(vm, module, function, args)

  defp start_mnesia(vm) do
    :ok = call(vm, :mnesia, :create_schema, [[:nonode@nohost]])
    :ok = call(vm, :mnesia, :start, [])
  end

  defp create_table(vm, name, storage) do
    {:atomic, :ok} =
      call(vm, :mnesia, :create_table, [name, [{storage, [:nonode@nohost]}]])

    for key <- 1..50, do: :ok = call(vm, :mnesia, :dirty_write, [{name, key, @secret}])
  end

  # Only the table's process may use its file, which it then can't read.
  @close_file """
  :sys.replace_state(server, fn head -> with :ok <- :file.close(elem(head, 4)), do: head end)
  """

  # Which it then can't write, as on a full disk.
  @lock_file """
  :sys.replace_state(server, fn head ->
    {:ok, read_only} = :file.open(file, [:raw, :binary, :read])
    put_elem(head, 4, read_only)
  end)
  """

  defp break_file(vm, name, how) do
    [server, file] = for item <- [:owner, :filename], do: call(vm, :dets, :info, [name, item])
    call(vm, Code, :eval_string, [how <> "\n:ok", [server: server, file: file]])
    :ok = call(vm, :mnesia, :dirty_write, [{name, :unwritten, @secret}])
  end

  # In a process of its own, as a table closes with the one that opened it.
  defp open_dets_on(vm, name, tmp_dir) do
    file = tmp_dir |> Path.join("#{name}.dets") |> String.to_charlist()

    keeper = """
    Agent.start(fn ->
      {:ok, name} = :dets.open_file(name, file: file)
      :ok = :dets.insert(name, {:key, secret})
    end)
    """

    binding = [name: name, file: file, secret: @secret]
    {{:ok, _keeper}, _binding} = call(vm, Code, :eval_string, [keeper, binding])
    name
  end

  defp tables_on(vm, kind, args \\ %{}, opts \\ []) do
    {:ok, result} = call(vm, Runtime, :ets, [Map.put(args, "kind", kind), opts])
    result
  end

  defp running?(vm, app),
    do: vm |> call(Application, :started_applications, []) |> List.keymember?(app, 0)

  describe "DETS" do
    test "lists each table's type, objects and file size, never its contents",
         %{test: test, tmp_dir: tmp_dir} do
      name = open_dets(test, tmp_dir, type: :bag)
      :ok = :dets.insert(name, for(key <- 1..50, do: {key, @secret}))
      info = :dets.info(name)

      result = tables("dets", %{"name" => inspect(name)})

      assert result.rows == [
               %{
                 node: to_string(node()),
                 name: inspect(name),
                 type: "bag",
                 size: 50,
                 file_size: info[:file_size],
                 mnesia_storage: nil,
                 error: nil
               }
             ]

      refute inspect(result, limit: :infinity) =~ @secret
    end

    test "lists tables whose name isn't an atom", %{test: test, tmp_dir: tmp_dir} do
      name = open_dets({test, 1}, tmp_dir)
      assert [%{name: found}] = tables("dets", %{"name" => to_string(test)}).rows
      assert found == inspect(name)
    end

    test "ranks by file size, and sorts by its other columns", %{test: test, tmp_dir: tmp_dir} do
      small = open_dets({test, :small}, tmp_dir)
      large = open_dets({test, :large}, tmp_dir)
      :ok = :dets.insert(large, for(key <- 1..5_000, do: {key, @secret}))
      ours = %{"name" => to_string(test)}

      names = fn args -> for row <- tables("dets", Map.merge(ours, args)).rows, do: row.name end
      assert names.(%{}) == [inspect(large), inspect(small)]
      assert names.(%{"order_by" => "memory", "direction" => "asc"}) == Enum.reverse(names.(%{}))
      assert names.(%{"order_by" => "size", "limit" => 1}) == [inspect(large)]
      assert names.(%{"order_by" => "name"}) == [inspect(small), inspect(large)]

      assert {:error, "Can't sort by \"owner\", only by " <> _} =
               Runtime.ets(%{"kind" => "dets", "order_by" => "owner"})
    end

    test "gives tables that don't answer an error row each, and keeps the others",
         %{test: test, tmp_dir: tmp_dir} do
      stuck = for number <- 1..12, do: open_dets({test, :stuck, number}, tmp_dir)
      fine = for number <- 1..3, do: open_dets({test, :fine, number}, tmp_dir)
      Enum.each(stuck, &block_dets/1)

      # A tenth of the timeout for each, one after the other, would take longer than it.
      result =
        tables("dets", %{"name" => to_string(test)}, timeout: to_timeout(second: 2))

      assert %{errors: [], total: 15} = result
      {failed, answered} = Enum.split(result.rows, 12)
      assert Enum.sort(for(row <- answered, do: row.name)) == Enum.map(fine, &inspect/1)
      assert Enum.all?(answered, &(&1.size == 0 and &1.error == nil))

      assert Enum.sort(for(row <- failed, do: row.name)) ==
               stuck |> Enum.map(&inspect/1) |> Enum.sort()

      assert Enum.all?(
               failed,
               &match?(%{type: nil, size: nil, file_size: nil, error: @timed_out}, &1)
             )
    end

    test "doesn't start DETS where nothing uses it", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      assert %{rows: [], errors: []} = tables_on(vm, "dets")
      assert call(vm, Process, :whereis, [:dets]) == nil
    end
  end

  describe "Mnesia" do
    test "lists each table's storage, objects, memory in bytes and copies, never its contents",
         %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)

      for storage <- [:ram_copies, :disc_copies, :disc_only_copies],
          do: create_table(vm, :"in_#{storage}", storage)

      word = call(vm, :erlang, :system_info, [:wordsize])

      expected =
        for {storage, unit} <- [disc_copies: word, disc_only_copies: 1, ram_copies: word] do
          %{
            node: "nonode@nohost",
            name: ":in_#{storage}",
            storage: to_string(storage),
            type: "set",
            size: 50,
            memory: call(vm, :mnesia, :table_info, [:"in_#{storage}", :memory]) * unit,
            copies: ["nonode@nohost"],
            error: nil
          }
        end

      result = tables_on(vm, "mnesia", %{"name" => "in_"})
      assert Enum.sort_by(result.rows, & &1.name) == expected
      assert result.rows == Enum.sort_by(result.rows, & &1.memory, :desc)
      refute inspect(result, limit: :infinity) =~ @secret

      # Among the ETS and DETS tables, those that Mnesia keeps say so.
      kept =
        for kind <- ["ets", "dets"], into: %{} do
          %{rows: rows} = tables_on(vm, kind, %{"name" => "in_"})
          {kind, Map.new(rows, &{&1.name, &1.mnesia_storage})}
        end

      assert kept == %{
               "ets" => %{":in_disc_copies" => "disc_copies", ":in_ram_copies" => "ram_copies"},
               "dets" => %{":in_disc_only_copies" => "disc_only_copies"}
             }

      assert {:ok, %{rows: [%{mnesia_storage: "ram_copies"}]}} =
               call(vm, Runtime, :ets_table, [%{"table" => ":in_ram_copies"}])

      assert %{rows: [%{mnesia_storage: nil}]} = tables_on(vm, "ets", %{"name" => ":ac_tab"})
    end

    test "gives a table that doesn't answer an error row with its storage and copies, and keeps the others",
         %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)
      create_table(vm, :stuck, :disc_only_copies)
      create_table(vm, :fine, :disc_only_copies)

      :ok = call(vm, :sys, :suspend, [call(vm, :dets, :info, [:stuck, :owner])])

      assert %{errors: [], rows: rows} =
               tables_on(vm, "mnesia", %{}, timeout: to_timeout(second: 1))

      assert %{size: 50, error: nil} = Enum.find(rows, &(&1.name == ":fine"))

      assert %{
               storage: "disc_only_copies",
               copies: ["nonode@nohost"],
               size: nil,
               memory: nil,
               error: @timed_out
             } = hd(rows)
    end

    test "gives a table whose file fails an error row, on DETS too, and keeps the others",
         %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)

      # Only the read that meets a failed write is told of it, so each has tables of its own.
      for {kind, bytes} <- [{"dets", :file_size}, {"mnesia", :memory}],
          {how, break, error} <- [
            {"closed", @close_file, "file error"},
            {"locked", @lock_file, "file error: bad file number"}
          ] do
        [fine, broken] = for name <- ~w[fine broken], do: :"#{kind}_#{how}_#{name}"
        for table <- [fine, broken], do: create_table(vm, table, :disc_only_copies)
        break_file(vm, broken, break)

        result = tables_on(vm, kind, %{"name" => "#{kind}_#{how}"})
        assert %{errors: [], rows: [failed, %{size: 50, error: nil} = answered]} = result
        assert answered.name == inspect(fine)
        assert %{^bytes => nil, size: nil, error: ^error} = failed
        assert failed.name == inspect(broken)
        refute inspect(result, limit: :infinity) =~ tmp_dir
      end
    end

    test "says that Mnesia isn't running, and doesn't start it", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)

      assert %{rows: [], errors: [], notes: [note]} = tables_on(vm, "mnesia")
      assert note == "Mnesia isn't running on nonode@nohost. It's never started from here."
      refute running?(vm, :mnesia)

      start_mnesia(vm)
      assert %{rows: [%{name: ":schema"}], notes: []} = tables_on(vm, "mnesia")

      :stopped = call(vm, :mnesia, :stop, [])
      assert %{rows: [], notes: [^note]} = tables_on(vm, "mnesia")
      refute running?(vm, :mnesia)
      assert %{rows: [_ | _], notes: []} = tables_on(vm, "ets", %{"name" => ":ac_tab"})
    end

    test "says that a node doesn't have Mnesia", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      true = call(vm, :code, :del_path, [:mnesia])

      assert %{rows: [], errors: [], notes: ["Mnesia isn't in the release on nonode@nohost."]} =
               tables_on(vm, "mnesia")

      assert %{rows: [_ | _], notes: []} = tables_on(vm, "ets", %{"name" => ":ac_tab"})
    end
  end

  describe "every kind" do
    test "lists each table once, with its kind and its bytes", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)
      for storage <- [:ram_copies, :disc_only_copies], do: create_table(vm, storage, storage)
      ours = open_dets_on(vm, :of_ours, tmp_dir)

      assert %{rows: rows, total: total, errors: []} = tables_on(vm, "all")
      assert total == length(rows)
      by_name = Enum.group_by(rows, & &1.name)

      assert [%{kind: "mnesia", storage: "ram_copies", bytes: bytes, memory: bytes}] =
               by_name[":ram_copies"]

      assert [%{kind: "mnesia", storage: "disc_only_copies", bytes: bytes, memory: bytes}] =
               by_name[":disc_only_copies"]

      assert [%{kind: "dets", bytes: bytes, file_size: bytes}] = by_name[inspect(ours)]
      assert [%{kind: "ets", bytes: bytes, memory: bytes}] = by_name[":ac_tab"]
      assert rows == Enum.sort_by(rows, & &1.bytes, :desc)
      refute inspect(rows, limit: :infinity) =~ @secret
    end

    test "sorts by kind, the largest of each first, and by owner", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)
      create_table(vm, :kept, :ram_copies)
      open_dets_on(vm, :of_ours, tmp_dir)

      %{rows: rows} = tables_on(vm, "all", %{"order_by" => "kind", "direction" => "desc"})
      assert rows |> Enum.map(& &1.kind) |> Enum.dedup() == ~w[mnesia ets dets]
      assert rows == Enum.sort_by(rows, &{&1.kind, &1.bytes}, :desc)

      %{rows: rows} = tables_on(vm, "all", %{"order_by" => "owner", "direction" => "asc"})
      {owned, others} = Enum.split_while(rows, &(&1.kind == "ets"))
      assert owned == Enum.sort_by(owned, & &1.owner_name)
      assert others |> Enum.map(& &1.kind) |> Enum.uniq() |> Enum.sort() == ~w[dets mnesia]
    end

    test "starts with the tables that can't be read, so that a limit keeps them",
         %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      start_mnesia(vm)
      create_table(vm, :stuck, :disc_only_copies)
      ours = open_dets_on(vm, :of_ours, tmp_dir)

      for table <- [:stuck, ours],
          do: :ok = call(vm, :sys, :suspend, [call(vm, :dets, :info, [table, :owner])])

      result = tables_on(vm, "all", %{"limit" => 3}, timeout: to_timeout(second: 1))
      assert %{errors: [], rows: [first, second, %{kind: "ets"}]} = result
      assert Enum.sort([first.name, second.name]) == [":of_ours", ":stuck"]
      assert %{error: @timed_out, bytes: nil} = first
      assert %{error: @timed_out, bytes: nil} = second
    end

    test "still lists the others where Mnesia isn't running", %{tmp_dir: tmp_dir} do
      vm = start_vm(tmp_dir)
      assert %{rows: rows, errors: [], notes: [note]} = tables_on(vm, "all")
      assert note =~ "Mnesia isn't running on nonode@nohost."
      assert rows |> Enum.map(& &1.kind) |> Enum.uniq() == ["ets"]
    end
  end

  describe "runtime_ets" do
    test "takes the kind of table, ETS unless it's told", %{test: test, tmp_dir: tmp_dir} do
      name = open_dets(test, tmp_dir)
      :ok = :dets.insert(name, {:key, @secret})
      Phantom.Test.start(router: Router)
      session = build_session(Router)

      result = call_tool(session, :runtime_ets, %{kind: "dets", name: inspect(name)})
      refute JSON.encode!(result) =~ @secret
      assert %{rows: [%{size: 1, file_size: file_size, error: nil}]} = result.structuredContent
      assert file_size > 0

      result = call_tool(session, :runtime_ets, %{kind: "mnesia", name: ":schema"})
      assert %{rows: [%{storage: "ram_copies", copies: [_ | _]}]} = result.structuredContent

      assert %{rows: [%{owner: _, memory: _}]} =
               call_tool(session, :runtime_ets, %{name: ":ac_tab"}).structuredContent
    end

    test "says that a window only measures with the kind ets", %{test: test, tmp_dir: tmp_dir} do
      name = inspect(open_dets(test, tmp_dir))
      :ets.new(test, [:named_table])
      args = %{"name" => name, "window_ms" => 1}

      for {kind, count} <- [{"dets", 1}, {"all", 2}] do
        assert %{rows: rows, notes: notes} = tables(kind, args)
        assert "window_ms only measures with kind ets." in notes
        assert length(rows) == count
        refute Enum.any?(rows, &Map.has_key?(&1, :size_delta))
      end

      assert %{rows: [%{size_delta: 0}], notes: []} = tables("ets", args)
    end

    test "doesn't read a kind that it doesn't know" do
      assert Runtime.ets(%{"kind" => "redis"}) ==
               {:error, ~s(There's no kind of table "redis", only ets, dets, mnesia, all.)}
    end
  end
end
