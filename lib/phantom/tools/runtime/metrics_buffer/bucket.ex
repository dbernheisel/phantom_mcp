defmodule Phantom.Tools.Runtime.MetricsBuffer.Bucket do
  @moduledoc false

  # One minute of a metric's tag set: an `:atomics` array that never grows.
  # Many processes write to a bucket at once, and an ETS row updated by
  # compare-and-replace costs each of them over 100 times as much.
  #
  # Slots hold integers, so a float is kept as its 64 bits.

  @count 1
  @first_at 2
  @last 3
  @sum 4
  @min 5
  @max 6
  @figures 6

  @largest 1.7976931348623157e308

  # Room to sum up the buckets of a window.
  @largest_sum 1.0e307

  # The bits of a NaN, which no Erlang float has.
  @unset -1

  @doc "A bucket that samples up to `max_samples` values."
  def new(max_samples, first_at) do
    bucket = :atomics.new(@figures + max_samples, signed: true)
    :atomics.put(bucket, @first_at, first_at)
    :atomics.put(bucket, @min, to_bits(@largest))
    :atomics.put(bucket, @max, to_bits(-@largest))
    for n <- 1..max_samples//1, do: :atomics.put(bucket, @figures + n, @unset)
    bucket
  end

  @doc "Adds a value, or returns `:error` for one that a float can't hold or sum up."
  def add(_bucket, value, _max_samples) when abs(value) > @largest_sum, do: :error

  def add(bucket, value, max_samples) do
    with :ok <- add_to_sum(bucket, value, :atomics.get(bucket, @sum)) do
      :atomics.put(bucket, @last, to_bits(value))
      update(bucket, @min, &min(&1, value))
      update(bucket, @max, &max(&1, value))
      sample(bucket, value, :atomics.add_get(bucket, @count, 1), max_samples)
    end
  end

  @doc "The bucket's figures, or nil while its first value is still being added."
  def read(bucket) do
    count = :atomics.get(bucket, @count)
    slots = :atomics.info(bucket).size - @figures

    samples =
      for n <- 1..slots//1,
          bits = :atomics.get(bucket, @figures + n),
          bits != @unset,
          do: to_float(bits)

    if count > 0 and (slots == 0 or samples != []) do
      %{
        count: count,
        first_at: :atomics.get(bucket, @first_at),
        last: get(bucket, @last),
        sum: get(bucket, @sum),
        min: get(bucket, @min),
        max: get(bucket, @max),
        samples: samples
      }
    end
  end

  @doc "The nearest-rank percentiles `ps` of what `read/1` has of some buckets, or nil without samples."
  # A busy minute's sample stands for more events than a quiet one's.
  def percentiles(buckets, ps) do
    samples =
      for %{samples: [_ | _] = samples, count: count} <- buckets,
          weight = count / length(samples),
          sample <- samples,
          do: {sample, weight}

    sorted = List.keysort(samples, 0)
    Enum.map(ps, &percentile(sorted, &1))
  end

  defp percentile([], _p), do: nil

  defp percentile(samples, p) do
    rank = (samples |> Enum.map(&elem(&1, 1)) |> Enum.sum()) * p / 100

    Enum.reduce_while(samples, 0, fn {sample, weight}, passed ->
      if passed + weight >= rank, do: {:halt, sample}, else: {:cont, passed + weight}
    end)
  end

  # Reservoir sampling: every value of the minute is as likely to be kept. The
  # hash stands in for `:rand`, whose seed would be left in the process that
  # emitted the event, or taken from it.
  defp sample(bucket, value, count, max_samples) when count <= max_samples,
    do: :atomics.put(bucket, @figures + count, to_bits(value))

  defp sample(_bucket, _value, _count, 0), do: :ok

  defp sample(bucket, value, count, max_samples) do
    slot = :erlang.phash2(count, count) + 1
    if slot <= max_samples, do: :atomics.put(bucket, @figures + slot, to_bits(value))
    :ok
  end

  defp add_to_sum(bucket, value, bits) do
    sum = to_float(bits) + value

    if abs(sum) > @largest_sum do
      :error
    else
      case :atomics.compare_exchange(bucket, @sum, bits, to_bits(sum)) do
        :ok -> :ok
        now -> add_to_sum(bucket, value, now)
      end
    end
  end

  defp update(bucket, slot, fun), do: update(bucket, slot, fun, :atomics.get(bucket, slot))

  defp update(bucket, slot, fun, bits) do
    with new when new != bits <- bits |> to_float() |> fun.() |> to_bits(),
         now when is_integer(now) <- :atomics.compare_exchange(bucket, slot, bits, new) do
      update(bucket, slot, fun, now)
    else
      _written_or_unchanged -> :ok
    end
  end

  defp get(bucket, slot), do: bucket |> :atomics.get(slot) |> to_float()

  defp to_bits(number) do
    <<bits::signed-64>> = <<number::float-64>>
    bits
  end

  defp to_float(bits) do
    <<number::float-64>> = <<bits::signed-64>>
    number
  end
end
