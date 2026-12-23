defmodule Phantom.Tools.Runtime.OsCollect do
  @moduledoc false

  # Runs on each observed node, as Phantom.Tools.Runtime.Collect does, and
  # reads OTP's os_mon there. It never starts os_mon.
  #
  # An application that doesn't list os_mon has none of its modules. When
  # os_mon is stopped, its functions log a warning and return zeros. So
  # `call/3` makes every call, only while the service is loaded and running.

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

    tasks = for {_name, read, _empty} <- services, do: Task.async(fn -> read(read) end)
    timeout = opts.window_ms + div(opts.timeout, 2)
    results = Task.yield_many(tasks, timeout: timeout, on_timeout: :kill_task)

    {row, notes} =
      services
      |> Enum.zip(results)
      |> Enum.reduce({%{node: node()}, []}, fn
        {{name, _read, _empty}, {_task, {:ok, {:ok, fields, missing}}}}, {row, notes} ->
          {Map.merge(row, fields), notes ++ missing_note(name, missing)}

        {{name, _read, empty}, {_task, failed}}, {row, notes} ->
          {Map.merge(row, empty), notes ++ [failure(name, failed)]}
      end)

    %{rows: [row], total: 1, notes: notes}
  end

  defp read(read) do
    Process.flag(:priority, :low)
    read.()
  catch
    # The service stopped during a call.
    :exit, _reason -> :error
  end

  defp call(service, function, args \\ []) do
    if Code.ensure_loaded?(service) and is_pid(Process.whereis(service)),
      do: apply(service, function, args),
      else: :not_running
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

  defp missing_note(_name, []), do: []

  defp missing_note(name, missing),
    do: ["os_mon's #{name} on #{node()} gave no reading for #{Enum.join(missing, ", ")}."]

  # cpu_sup reports the use since the same process last asked, and to a
  # process that never did, the average since boot. So the first answer only
  # starts the window.
  defp cpu(window_ms) do
    loads = %{
      load_1m: load(call(:cpu_sup, :avg1)),
      load_5m: load(call(:cpu_sup, :avg5)),
      load_15m: load(call(:cpu_sup, :avg15))
    }

    case call(:cpu_sup, :util, [[:detailed]]) do
      :not_running ->
        :not_running

      {[_ | _] = cpus, _busy, _idle, _} ->
        cpu_fields(loads, length(cpus), cpu_percent(cpus, monitored_by(), window_ms))

      _error ->
        cpu_fields(loads, nil, nil)
    end
  end

  defp cpu_fields(loads, count, percent) do
    fields = Map.merge(loads, %{cpu_count: count, cpu_percent: percent})
    {:ok, fields, for({field, nil} <- Enum.sort(fields), do: field)}
  end

  # The second answer covers the window only when cpu_sup still had the first
  # and it was for the same CPUs. Otherwise it counts some or all from boot.
  defp cpu_percent(cpus, monitored_by, window_ms) do
    Process.sleep(window_ms)

    with {^cpus, busy, _idle, _} <- call(:cpu_sup, :util, [[:detailed]]),
         ^monitored_by <- monitored_by() do
      busy |> Enum.sum_by(&elem(&1, 1)) |> Float.round(1)
    else
      _ -> nil
    end
  end

  # cpu_sup keeps the first answer in a server of its own, which monitors this
  # process and which it replaces after a measurement times out.
  defp monitored_by do
    {:monitored_by, pids} = Process.info(self(), :monitored_by)
    Enum.sort(pids)
  end

  # cpu_sup's loads are 256 times what `uptime` shows.
  defp load(value) when is_integer(value), do: Float.round(value / 256, 2)
  defp load(_error), do: nil

  defp memory do
    case call(:memsup, :get_system_memory_data) do
      [_ | _] = data -> memory_fields(Map.new(data))
      [] -> :error
      :not_running -> :not_running
    end
  end

  defp memory_fields(data) do
    memory = %{
      total_bytes: data[:system_total_memory] || data[:total_memory],
      available_bytes: data[:available_memory],
      free_bytes: data[:free_memory],
      cached_bytes: data[:cached_memory],
      buffered_bytes: data[:buffered_memory]
    }

    {:ok, %{memory: memory, swap: swap(data)}, []}
  end

  defp swap(%{total_swap: total, free_swap: free}), do: %{total_bytes: total, free_bytes: free}
  defp swap(_not_reported), do: nil

  # The result of disksup's last periodic check. Its get_disk_info/0 would run
  # `df` in the one process that every caller shares, and those runs would queue
  # up there, whatever this node's timeout. It reports a disk of size 0 when it
  # has none.
  defp disks do
    case call(:disksup, :get_disk_data) do
      :not_running -> :not_running
      data -> disk_fields(data)
    end
  end

  defp disk_fields(data) do
    disks =
      for {mount, total_kib, used_percent} when total_kib > 0 <- data do
        %{
          mounted_on: IO.iodata_to_binary(mount),
          total_bytes: total_kib * 1024,
          used_percent: used_percent
        }
      end

    disks = Enum.sort_by(disks, & &1.used_percent, :desc)
    {:ok, %{disk_count: length(disks), disks: disks}, []}
  end
end
