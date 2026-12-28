defmodule Phantom.DashboardTest.Metrics do
  # As an application's telemetry module.
  import Telemetry.Metrics

  def metrics do
    [
      summary("dashboard_test.checkout.duration", unit: {:native, :millisecond}, tags: [:method]),
      counter("dashboard_test.checkout.count", tags: [:method]),
      sum("dashboard_test.checkout.items", tags: [:method]),
      last_value("dashboard_test.checkout.memory", unit: :byte)
    ]
  end

  def long, do: [summary("dashboard_test.backup.duration", unit: :second)]
  def none, do: []
  def broken, do: raise("no metrics today")

  def checkout do
    measurements = %{
      duration: System.convert_time_unit(105, :millisecond, :native),
      items: 1_500,
      memory: 2_097_152
    }

    :telemetry.execute([:dashboard_test, :checkout], measurements, %{method: "post"})
  end

  def backup(seconds),
    do: :telemetry.execute([:dashboard_test, :backup], %{duration: seconds}, %{})

  # LiveDashboard's callback for what an application kept of a metric.
  def history(%{name: [_, _, :memory]}) do
    for {bytes, time} <- [{1_024, 1_766_500_000_000_000}, {3_145_728, 1_766_500_060_000_000}],
        do: %{label: nil, measurement: bytes, time: time}
  end

  def history(_metric), do: []
end
