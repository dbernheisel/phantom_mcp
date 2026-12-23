defmodule Test.Metrics do
  @moduledoc false

  # An application's metrics, as `runtime_metrics` reads them on each node.

  import Telemetry.Metrics

  def metrics, do: [counter("runtime_metrics_test.node.count", tags: [:from])]

  def history(_metric),
    do: [%{label: to_string(node()), measurement: 1, time: System.system_time(:microsecond)}]
end
