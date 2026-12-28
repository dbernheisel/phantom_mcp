defmodule Phantom.Tools.Runtime.TableCollect do
  @moduledoc false

  # Lists the DETS and Mnesia tables of the node it runs on, called over `:erpc` as
  # `Phantom.Tools.Runtime.Collect` is. Metadata only: never what's in a table.

  alias Phantom.Tools.Runtime.Collect

  # Not every release has Mnesia.
  @compile {:no_warn_undefined, :mnesia}

  @unread %{size: nil, error: nil}

  def dets(opts) do
    Collect.low_priority()
    {tables, notes} = dets_tables(opts)
    tables |> read_each(opts.timeout) |> finish(opts, notes)
  end

  def mnesia(opts) do
    Collect.low_priority()
    {tables, notes} = mnesia_tables(opts)
    tables |> read_each(opts.timeout) |> finish(opts, notes)
  end

  # Every kind's, each table once: one that Mnesia keeps is not listed as ETS's or DETS's too.
  # Those that can be stuck are read together, to share the rounds of `read_each/2`.
  def all(opts) do
    Collect.low_priority()
    {ets, ets_notes} = Collect.ets_rows(opts)
    {dets, dets_notes} = dets_tables(opts)
    {mnesia, mnesia_notes} = mnesia_tables(opts)

    dets = for {table, %{mnesia_storage: nil} = row, read} <- dets, do: {table, row, read}
    read = read_each(of_kind(dets, :dets) ++ of_kind(mnesia, :mnesia), opts.timeout)
    ets = for %{mnesia_storage: nil} = row <- ets, do: Map.put(row, :kind, :ets)

    (ets ++ read)
    |> Enum.map(&Map.put(&1, :bytes, &1[:file_size] || &1[:memory]))
    |> finish(opts, ets_notes ++ dets_notes ++ mnesia_notes)
  end

  defp of_kind(tables, kind),
    do: for({table, row, read} <- tables, do: {table, Map.put(row, :kind, kind), read})

  @doc """
  Sorts the rows of tables. Those that couldn't be read come first, for a limit to keep them,
  and the largest first among the same.
  """
  def sort(rows, field, direction) do
    {unread, read} =
      rows
      |> Collect.sort_rows(:bytes, :desc)
      |> Collect.sort_rows(field, direction)
      |> Enum.split_with(& &1[:error])

    unread ++ read
  end

  defp finish(rows, opts, notes) do
    sorted = sort(rows, opts.order_by, opts.direction)
    %{rows: Enum.take(sorted, opts.limit), total: length(rows), notes: notes}
  end

  # Each table with what's known of it, and what reads the rest.
  defp dets_tables(opts) do
    {tables, notes} = Collect.cap(open_dets(), opts.max_collect, "tables")
    mnesia = mnesia_storage([:disc_only_copies])

    {for(table <- tables, do: {table, dets_row(table, mnesia), &dets_figures/1}) |> named(opts),
     notes}
  end

  defp mnesia_tables(opts) do
    case local_tables() do
      {:ok, tables} ->
        {tables, notes} = Collect.cap(tables, opts.max_collect, "tables")
        {tables |> Enum.flat_map(&mnesia_table/1) |> named(opts), notes}

      {:error, why} ->
        {[], [why]}
    end
  end

  defp named(tables, opts),
    do: Enum.filter(tables, fn {_table, row, _read} -> Collect.contains?(row.name, opts.name) end)

  @doc "The tables that Mnesia keeps here in one of `storages`, by name, with which."
  def mnesia_storage(storages) do
    case local_tables() do
      {:ok, tables} ->
        for {table, storage} <- Enum.flat_map(tables, &storage_of/1),
            storage in storages,
            into: %{},
            do: {table, storage}

      {:error, _why} ->
        %{}
    end
  end

  defp dets_row(table, mnesia) do
    %{
      node: node(),
      name: inspect(table),
      type: nil,
      file_size: nil,
      mnesia_storage: mnesia[table]
    }
  end

  # :dets.all/0 starts DETS' server where nothing has used it yet.
  defp open_dets, do: if(Process.whereis(:dets), do: :dets.all(), else: [])

  # Those with a copy on this node. Of another, Mnesia says here that it has no objects.
  defp local_tables do
    cond do
      not Code.ensure_loaded?(:mnesia) ->
        {:error, "Mnesia isn't in the release on #{node()}."}

      :mnesia.system_info(:is_running) != :yes ->
        {:error, "Mnesia isn't running on #{node()}. It's never started from here."}

      true ->
        {:ok, :mnesia.system_info(:local_tables)}
    end
  catch
    :exit, {:aborted, _stopped_since} ->
      {:error, "Mnesia isn't running on #{node()}. It's never started from here."}
  end

  defp dets_figures(table) do
    with info when is_list(info) <- dets_info(table),
         do: %{type: info[:type], size: info[:size], file_size: info[:file_size]}
  end

  # It writes what it still has to before it answers, which can fail.
  defp dets_info(table) do
    case :dets.info(table) do
      info when is_list(info) -> info
      :undefined -> :gone
      {:error, {:file_error, _file, why}} -> %{error: file_error(why)}
      _damaged_file -> %{error: "file error"}
    end
  end

  # Of a write, with how many were written before it.
  defp file_error({written, why}) when is_integer(written), do: file_error(why)
  defp file_error(why) when is_atom(why), do: "file error: #{:file.format_error(why)}"
  defp file_error(_why), do: "file error"

  # Not from Mnesia, which says that a table whose file fails has no objects.
  defp mnesia_figures(table), do: mnesia_figures(table, :mnesia.table_info(table, :storage_type))

  defp mnesia_figures(table, :disc_only_copies) do
    case dets_info(table) do
      :gone -> %{error: "not loaded yet"}
      %{error: _why} = unread -> unread
      info -> %{size: info[:size], memory: info[:file_size]}
    end
  end

  defp mnesia_figures(table, storage) do
    case {:mnesia.table_info(table, :size), :mnesia.table_info(table, :memory)} do
      {size, memory} when is_integer(size) and is_integer(memory) ->
        %{size: size, memory: bytes(memory, storage)}

      _undefined ->
        %{error: "not loaded yet"}
    end
  end

  # From Mnesia's own tables, so a table that's stuck has them too.
  defp mnesia_table(table) do
    for {table, storage} <- storage_of(table) do
      {table,
       %{
         node: node(),
         name: inspect(table),
         storage: storage,
         type: :mnesia.table_info(table, :type),
         memory: nil,
         copies: table |> copies() |> Enum.sort()
       }, &mnesia_figures/1}
    end
  catch
    :exit, {:aborted, _deleted_since} -> []
  end

  defp storage_of(table) do
    [{table, storage(:mnesia.table_info(table, :storage_type))}]
  catch
    :exit, {:aborted, _deleted_since} -> []
  end

  # A backend of a library's own, by the name that library gave it.
  defp storage({:ext, name, _module}), do: name
  defp storage(storage), do: storage

  defp copies(table) do
    own =
      Enum.flat_map(~w[ram_copies disc_copies disc_only_copies]a, &:mnesia.table_info(table, &1))

    others = for {_backend, nodes} <- :mnesia.table_info(table, :external_copies), do: nodes
    Enum.concat([own | others])
  end

  defp bytes(words, storage) when storage in [:ram_copies, :disc_copies],
    do: words * :erlang.system_info(:wordsize)

  # What a library's own backend counts in, only it knows.
  defp bytes(_unknown, _storage), do: nil

  # A table's process can be stuck, and then never answers. Each has a tenth of the node's
  # timeout, and at most five rounds of them are read, so that stuck ones cost a row each,
  # not the other rows.
  defp read_each(tables, timeout) do
    tables
    |> Task.async_stream(fn {table, _row, read} -> read_one(table, read) end,
      max_concurrency: max(System.schedulers_online(), div(length(tables), 5) + 1),
      timeout: div(timeout, 10),
      on_timeout: :kill_task
    )
    |> Enum.zip(tables)
    |> Enum.flat_map(fn
      {{:ok, :gone}, _table} -> []
      {{:ok, figures}, table} -> [row(table, figures)]
      {{:exit, :timeout}, table} -> [row(table, %{error: "timed out reading the table"})]
    end)
  end

  defp row({_table, row, _read}, figures), do: @unread |> Map.merge(row) |> Map.merge(figures)

  defp read_one(table, read) do
    read.(table)
  catch
    :exit, {:aborted, _deleted_since} -> :gone
  end
end
