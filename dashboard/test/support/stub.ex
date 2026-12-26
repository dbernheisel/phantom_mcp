defmodule Phantom.DashboardTest.Stub do
  # Replaces a module of another node with one that has these functions only.
  def define(node, module, functions) do
    :erpc.call(node, Code, :eval_string, [
      """
      Code.compiler_options(ignore_module_conflict: true)

      defmodule #{inspect(module)} do
        #{functions}
      end
      """
    ])

    :ok
  end

  # Has another node answer with `rows` when it's asked for what `function` of the runtime's
  # `collector` reads, cut to the limit it's asked for.
  def answer(node, collector, function, rows, functions \\ "") do
    :ok = :erpc.call(node, :persistent_term, :put, [{collector, function}, rows])

    define(node, collector, """
    def #{function}(opts) do
      rows = :persistent_term.get({#{inspect(collector)}, #{inspect(function)}})
      shown = for row <- Enum.take(rows, opts[:limit] || 1), do: Map.put(row, :node, node())
      %{rows: shown, total: length(rows), notes: []}
    end

    #{functions}
    """)
  end
end
