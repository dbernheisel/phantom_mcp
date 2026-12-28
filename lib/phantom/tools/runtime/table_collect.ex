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
    {tables, notes} = Collect.cap(open_dets(), opts.max_collect, "tables")
    mnesia = mnesia_storage([:disc_only_copies])

    tables
    |> Enum.map(&{&1, dets_row(&1, mnesia)})
    |> list(opts, notes, fn table ->
      with info when is_list(info) <- dets_info(table),
           do: %{type: info[:type], size: info[:size], file_size: info[:file_size]}
    end)
  end

  def mnesia(opts) do
    Collect.low_priority()

    case local_tables() do
      {:ok, tables} ->
        {tables, notes} = Collect.cap(tables, opts.max_collect, "tables")

        tables
        |> Enum.flat_map(&mnesia_table/1)
        |> list(opts, notes, &mnesia_figures(&1, :mnesia.table_info(&1, :storage_type)))

      {:error, why} ->
        %{rows: [], total: 0, notes: [why]}
    end
  end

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
         memory: nil,
         copies: table |> copies() |> Enum.sort()
       }}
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

  defp list(tables, opts, notes, read) do
    tables
    |> Enum.filter(fn {_table, row} -> Collect.contains?(row.name, opts.name) end)
    |> read_each(read, opts.timeout)
    |> Collect.finish(opts, notes)
  end

  # A table's process can be stuck, and then never answers. Each has a tenth of the node's
  # timeout, and at most five rounds of them are read, so that stuck ones cost a row each,
  # not the other rows.
  defp read_each(tables, read, timeout) do
    tables
    |> Task.async_stream(fn {table, _row} -> read_one(table, read) end,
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

  defp row({_table, row}, figures), do: @unread |> Map.merge(row) |> Map.merge(figures)

  defp read_one(table, read) do
    read.(table)
  catch
    :exit, {:aborted, _deleted_since} -> :gone
  end
end
