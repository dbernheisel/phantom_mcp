defmodule Phantom.Dashboard.CallTree do
  @moduledoc false
  # Draws the calls that `Phantom.Tools.Runtime.trace/2` returns with `calls: true`, as a
  # table in their order and as a flame graph. Sizes are attributes of SVGs that the server
  # makes, since a content security policy can block styles in the page.
  #
  # A call always has a higher ID than its caller.
  use Phoenix.Component

  import Phantom.Dashboard.Components

  # In percent, so that the shortest call can be seen.
  @narrowest 0.5
  @bar_height 24

  ## Sequence

  @doc """
  The calls in order, each below its caller. Each has its caller's function, its `:depth`,
  and when it ran, `:x` and `:width`, in percent of the outermost call around it.
  """
  def sequence(calls) do
    placed = place(calls)
    spans = calls |> Enum.group_by(&placed[&1.id].outermost) |> Map.new(&span/1)

    calls
    |> Enum.sort_by(&{placed[&1.id].outermost, &1.id})
    |> Enum.map(fn call ->
      %{outermost: outermost, depth: depth, caller: caller} = placed[call.id]
      {x, width} = ran(call, spans[outermost])
      Map.merge(call, %{caller: caller, depth: depth, x: x, width: width})
    end)
  end

  defp place(calls) do
    Enum.reduce(calls, %{}, fn call, placed ->
      place =
        case placed[call.caller] do
          nil -> %{outermost: call.id, depth: 0, caller: nil}
          above -> %{above | depth: above.depth + 1, caller: above.function}
        end

      Map.put(placed, call.id, Map.put(place, :function, call.function))
    end)
  end

  # From the start of the outermost call to the last end that's known.
  defp span({outermost, [first | _] = calls}) do
    ended_at = calls |> Enum.map(&(&1.started_ns + (&1.time_ns || 0))) |> Enum.max()
    {outermost, {first.started_ns, ended_at - first.started_ns}}
  end

  defp ran(%{time_ns: nil}, _span), do: {nil, nil}

  defp ran(_too_fast_to_measure, {_from, 0}), do: {0.0, 100.0}

  defp ran(call, {from, length}) do
    x = min(percent(call.started_ns - from, length), 100 - @narrowest)
    {x, call.time_ns |> percent(length) |> max(@narrowest)}
  end

  attr :calls, :list, required: true
  attr :module, :string, required: true
  attr :shown, :integer, required: true, doc: "the most calls to show"

  def sequence_table(assigns) do
    ~H"""
    <.cut_rows rows={@calls} shown={@shown} />
    <div class="scroll">
      <table class="sequence">
        <thead>
          <tr>
            <th>Function</th>
            <th>Called by</th>
            <th>Process</th>
            <th class="num">Started</th>
            <th class="num">Time</th>
            <th class="ran">When it ran</th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={call <- @calls |> sequence() |> Enum.take(@shown)}
            class={call.depth == 0 && "outermost"}
          >
            <td>
              <span :for={_level <- 1..min(call.depth, 10)//1} class="indent"></span><code>{short(
                call.function,
                @module
              )}</code>
            </td>
            <td><code>{if call.caller, do: short(call.caller, @module), else: "–"}</code></td>
            <td>{if call.depth == 0, do: call.process}</td>
            <td class="num"><.quantity text={time(call.started_ns)} /></td>
            <td class="num">
              <.quantity text={if call.time_ns, do: time(call.time_ns)} />
            </td>
            <td class="ran">
              <svg :if={call.width} aria-hidden="true">
                <rect x={"#{call.x}%"} width={"#{call.width}%"} height="100%" />
              </svg>
              <span :if={!call.width} class="mute">Not finished</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <p class="mute">
      {only(@module)} A call that did not finish during the trace has no time.
    </p>
    """
  end

  ## Flame graph

  @doc """
  The `:bars` of a flame graph, the widest first: the calls of a function with the same
  callers are one bar, and those that didn't finish another. `:x` and `:width` are in percent
  of the graph.

  A call without a time is as wide as the calls below it that have one. `:unfinished` and
  `:too_short`, for those that finished, count the calls that have no bar.
  """
  def flame(calls) do
    bars = calls |> bars(widths(calls)) |> lay_out()
    {drawn, empty} = Enum.split_with(bars, &(&1.width > 0))

    {too_short, unfinished} = Enum.split_with(empty, & &1.finished?)

    %{
      bars: Enum.sort_by(drawn, &{-&1.width, &1.depth}),
      unfinished: count_calls(unfinished),
      too_short: count_calls(too_short)
    }
  end

  defp count_calls(bars), do: bars |> Enum.map(& &1.calls) |> Enum.sum()

  # How wide each call is, and its callers with it.
  defp widths(calls) do
    {widths, _below} =
      calls
      |> Enum.reverse()
      |> Enum.reduce({%{}, %{}}, fn call, {widths, below} ->
        width = max(call.time_ns || 0, Map.get(below, call.id, 0))
        {Map.put(widths, call.id, width), Map.update(below, call.caller, width, &(&1 + width))}
      end)

    widths
  end

  # In the order they were first called, so each comes after its caller's.
  defp bars(calls, widths) do
    {bars, _bar_of_call} =
      Enum.reduce(calls, {%{}, %{}}, fn call, {bars, bar_of_call} ->
        above = bar_of_call[call.caller]
        key = {above && above.id, call.function, call.time_ns != nil}
        bar = bars[key] || new_bar(map_size(bars), call, above)

        bar = %{
          bar
          | calls: bar.calls + 1,
            time_ns: bar.time_ns + (call.time_ns || 0),
            width: bar.width + widths[call.id]
        }

        {Map.put(bars, key, bar), Map.put(bar_of_call, call.id, bar)}
      end)

    bars |> Map.values() |> Enum.sort_by(& &1.id)
  end

  defp new_bar(id, call, above) do
    %{
      id: id,
      above: above && above.id,
      caller: above && above.function,
      depth: if(above, do: above.depth + 1, else: 0),
      function: call.function,
      finished?: call.time_ns != nil,
      calls: 0,
      time_ns: 0,
      width: 0
    }
  end

  # Side by side below their caller's bar, from its left.
  defp lay_out(bars) do
    total = for(%{above: nil, width: width} <- bars, do: width) |> Enum.sum() |> max(1)

    {bars, _next} =
      Enum.map_reduce(bars, %{nil => 0}, fn bar, next ->
        x = next[bar.above]
        next = next |> Map.put(bar.above, x + bar.width) |> Map.put(bar.id, x)
        {%{bar | width: percent(bar.width, total)} |> Map.put(:x, percent(x, total)), next}
      end)

    bars
  end

  attr :calls, :list, required: true
  attr :module, :string, required: true
  attr :shown, :integer, required: true, doc: "the most bars to draw"

  def flame_graph(assigns) do
    %{bars: bars} = flame = flame(assigns.calls)
    shown = Enum.take(bars, assigns.shown)
    levels = shown |> Enum.map(&(&1.depth + 1)) |> Enum.max(fn -> 0 end)

    assigns =
      assign(assigns,
        bars: bars,
        drawn: shown,
        height: levels * @bar_height,
        bar_height: @bar_height,
        without_bar: [
          {flame.unfinished, "that did not finish"},
          {flame.too_short, "too short to draw"}
        ]
      )

    ~H"""
    <p :if={length(@bars) > @shown} class="mute">
      Showing the {format_number(@shown)} widest bars of {format_number(length(@bars))}.
    </p>
    <p :if={@bars == []}>No call took long enough to draw.</p>
    <div :if={@bars != []} class="scroll">
      <svg class="flame" height={@height} role="img" aria-label={"Flame graph of #{@module}"}>
        <svg
          :for={bar <- @drawn}
          class={!bar.finished? && "untimed"}
          x={"#{bar.x}%"}
          y={bar.depth * @bar_height}
          width={"#{bar.width}%"}
          height={@bar_height}
        >
          <title>{about(bar, @module)}</title>
          <rect width="100%" height="100%" />
          <text x="6" y="16">{label(bar, @module)}</text>
        </svg>
      </svg>
    </div>
    <p :for={{calls, which} <- @without_bar} :if={calls > 0} class="mute">
      {count(calls, "call", "calls")} {which} {if calls == 1, do: "has", else: "have"} no bar.
    </p>
    <p :if={@bars != []} class="mute">
      Each bar is a function, below the one that called it. Its width is the time of its calls,
      or of the calls below them when that is longer. Point at a bar for its calls and time.
    </p>
    <p class="mute">
      {only(@module)} Calls that did not finish have a dashed bar of their own, only as wide as
      the calls below it.
    </p>
    """
  end

  defp label(%{finished?: false} = bar, module), do: short(bar.function, module)
  defp label(bar, module), do: "#{short(bar.function, module)} · #{time(bar.time_ns)}"

  defp about(bar, module) do
    caller = if bar.caller, do: ", called by #{short(bar.caller, module)}"
    time = if bar.finished?, do: "#{time(bar.time_ns)} in all", else: "not finished"
    "#{short(bar.function, module)}#{caller}: #{count(bar.calls, "call", "calls")}, #{time}"
  end

  ## Both

  defp only(module),
    do:
      "Only the functions of #{module} appear. Time in other functions counts for the " <>
        "function that called them."

  # The page's heading names the module, as it was typed: `string` is `:string` too.
  defp short(function, module) do
    name = module |> String.trim_leading(":") |> String.trim_leading("Elixir.")
    String.replace(function, [~s(:"#{name}".), ":#{name}.", "#{name}."], "")
  end

  # Rounded as the table by function rounds.
  defp time(ns), do: ns |> div(1_000) |> format_microseconds()

  defp percent(part, whole), do: Float.round(part / whole * 100, 3)
end
