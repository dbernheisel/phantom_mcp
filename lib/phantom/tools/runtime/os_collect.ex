defmodule Phantom.Tools.Runtime.OsCollect do
  @moduledoc false

  # Runs on each observed node, as Phantom.Tools.Runtime.Collect does, and
  # reads OTP's os_mon there. It never starts os_mon.
  #
  # An application that doesn't list os_mon has none of its modules. When
  # os_mon is stopped, its functions log a warning and return zeros. So each
  # service is called only while its module is loaded and it's registered.

  @compile {:no_warn_undefined, [:cpu_sup, :memsup, :disksup]}

  # os_mon's functions wait without limit, as when disksup's own `df` hangs.
  # Each service gets the window and half the node's timeout, so one that hangs
  # doesn't lose the others.
  def os(opts) do
    Process.flag(:priority, :low)

    if Process.whereis(:os_mon_sup),
      do: read_services(opts),
      else: %{rows: [], total: 0, notes: [not_running()]}
  end

  defp read_services(opts) do
    services = [
      {:cpu_sup, fn -> cpu(opts.window_ms) end,
       %{cpu_count: nil, cpu_percent: nil, load_1m: nil, load_5m: nil, load_15m: nil}},
      {:memsup, &memory/0, %{memory: nil, swap: nil}},
      {:disksup, &disks/0, %{disk_count: nil, disks: []}}
    ]

    tasks = for {name, read, _empty} <- services, do: Task.async(fn -> read(name, read) end)
    timeout = opts.window_ms + div(opts.timeout, 2)
    results = Task.yield_many(tasks, timeout: timeout, on_timeout: :kill_task)

    {row, notes} =
      services
      |> Enum.zip(results)
      |> Enum.reduce({%{node: node()}, []}, fn
        {_service, {_task, {:ok, {:ok, fields}}}}, {row, notes} ->
          {Map.merge(row, fields), notes}

        {{name, _read, empty}, {_task, failed}}, {row, notes} ->
          {Map.merge(row, empty), notes ++ [failure(name, failed)]}
      end)

    %{rows: [row], total: 1, notes: notes}
  end

  defp read(name, read) do
    if Code.ensure_loaded?(name) and is_pid(Process.whereis(name)),
      do: read.(),
      else: :not_running
  catch
    # The service stopped meanwhile.
    :exit, _reason -> :error
  end

  defp not_running do
    "os_mon isn't running on #{node()}. Add :os_mon to extra_applications in mix.exs " <>
      "and restart the application to see its CPU, memory, swap and disks."
  end

  defp failure(name, {:ok, :not_running}) do
    "os_mon's #{name} isn't running on #{node()}, so its fields are empty. " <>
      "os_mon's config turns it off, or it doesn't support this OS."
  end

  defp failure(name, _error_or_timeout),
    do: "os_mon's #{name} on #{node()} gave no reading, so its fields are empty."

  # cpu_sup reports the use since the same process last asked, and to a
  # process that never did, the average since boot. So the first answer only
  # starts the window. If it failed or was forgotten since, the second is that
  # average, and is dropped.
  defp cpu(window_ms) do
    cpu_sup = Process.whereis(:cpu_sup)

    with {[_ | _], _busy, _idle, _} <- :cpu_sup.util([:detailed]),
         monitored_by = monitored_by(),
         :ok <- Process.sleep(window_ms),
         {[_ | _] = cpus, busy, _idle, _} <- :cpu_sup.util([:detailed]),
         {^cpu_sup, ^monitored_by} <- {Process.whereis(:cpu_sup), monitored_by()},
         [load_1m, load_5m, load_15m] <-
           Enum.filter([:cpu_sup.avg1(), :cpu_sup.avg5(), :cpu_sup.avg15()], &is_integer/1) do
      {:ok,
       %{
         cpu_count: length(cpus),
         cpu_percent: busy |> Enum.sum_by(&elem(&1, 1)) |> Float.round(1),
         load_1m: load(load_1m),
         load_5m: load(load_5m),
         load_15m: load(load_15m)
       }}
    else
      _ -> :error
    end
  end

  # cpu_sup keeps the first answer in a server of its own, which monitors this
  # process and which it replaces after a measurement times out.
  defp monitored_by do
    {:monitored_by, pids} = Process.info(self(), :monitored_by)
    Enum.sort(pids)
  end

  # cpu_sup's loads are 256 times what `uptime` shows.
  defp load(value), do: Float.round(value / 256, 2)

  defp memory do
    case Map.new(:memsup.get_system_memory_data()) do
      data when data == %{} ->
        :error

      data ->
        {:ok,
         %{
           memory: %{
             total_bytes: data[:system_total_memory] || data[:total_memory],
             available_bytes: data[:available_memory],
             free_bytes: data[:free_memory],
             cached_bytes: data[:cached_memory],
             buffered_bytes: data[:buffered_memory]
           },
           swap: swap(data)
         }}
    end
  end

  defp swap(%{total_swap: total, free_swap: free}), do: %{total_bytes: total, free_bytes: free}
  defp swap(_not_reported), do: nil

  # The result of disksup's last periodic check. Its get_disk_info/0 would run
  # `df` in the one process that every caller shares, and those runs would queue
  # up there, whatever this node's timeout. It reports a disk of size 0 when it
  # has none.
  defp disks do
    disks =
      for {mount, total_kib, used_percent} when total_kib > 0 <- :disksup.get_disk_data() do
        %{
          mounted_on: IO.iodata_to_binary(mount),
          total_bytes: total_kib * 1024,
          used_percent: used_percent
        }
      end

    {:ok, %{disk_count: length(disks), disks: Enum.sort_by(disks, & &1.used_percent, :desc)}}
  end
end
