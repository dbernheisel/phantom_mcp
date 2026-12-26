defmodule Phantom.Tools.Runtime.PhoenixCollect do
  @moduledoc false

  # Collects `runtime_phoenix` on each observed node, called over `:erpc` in a
  # process of its own, like `Phantom.Tools.Runtime.Collect`.
  #
  # Phoenix is optional, so nothing here names a Phoenix function or struct
  # at compile time: endpoints and routers are found at runtime and called
  # as module values. LiveViews and channels are found by the
  # `$process_label` Phoenix sets, read alone from the process dictionary.
  # Only `live_views` reads process state, and only to measure assigns.

  def endpoints(opts) do
    with_loaded(Phoenix.Endpoint, "Phoenix", fn ->
      Process.flag(:priority, :low)

      Process.registered()
      |> Enum.filter(&endpoint?/1)
      |> Enum.map(&endpoint_row/1)
      |> Enum.filter(&contains?(&1.endpoint, opts.name))
      |> finish(opts, nil, [])
    end)
  end

  def unreachable_routes(opts) do
    with_loaded(Phoenix.Router, "Phoenix", fn ->
      Process.flag(:priority, :low)

      for {module, _file} <- :code.all_loaded(),
          router?(module),
          contains?(inspect(module), opts.name),
          row <- unreachable(module) do
        row
      end
      |> finish(opts, nil, [])
    end)
  end

  def live_views(opts) do
    with_loaded(Phoenix.LiveView, "Phoenix LiveView", fn ->
      Process.flag(:priority, :low)
      {pids, notes} = cap(Process.list(), opts.max_collect, "processes")
      order_by = if opts.window_ms > 0, do: :memory_delta, else: :memory

      pids
      |> sample_live_views(opts.window_ms)
      |> Enum.group_by(& &1.view)
      |> Enum.map(&view_row/1)
      |> Enum.filter(&contains?(&1.view, opts.name))
      |> finish(opts, order_by, notes)
      |> with_assigns(opts)
    end)
  end

  def channels(opts) do
    with_loaded(Phoenix.Channel, "Phoenix", fn ->
      Process.flag(:priority, :low)
      {pids, notes} = cap(Process.list(), opts.max_collect, "processes")

      pids
      |> Enum.flat_map(&channel/1)
      |> Enum.group_by(& &1.module)
      |> Enum.map(&channel_row/1)
      |> Enum.filter(&contains?(&1.module, opts.name))
      |> finish(opts, :count, notes)
    end)
  end

  def pubsub(opts) do
    with_loaded(Phoenix.PubSub, "Phoenix.PubSub", fn ->
      Process.flag(:priority, :low)

      {rows, notes} =
        Process.registered()
        |> Enum.filter(&pubsub?/1)
        |> Enum.map(&topics(&1, opts))
        |> Enum.reduce({[], []}, fn {rows, notes}, {all_rows, all_notes} ->
          {rows ++ all_rows, notes ++ all_notes}
        end)

      rows
      |> Enum.filter(&contains?(&1.topic, opts.name))
      |> finish(opts, :subscribers, notes)
    end)
  end

  defp with_loaded(module, name, collect) do
    if Code.ensure_loaded?(module),
      do: collect.(),
      else: %{rows: [], total: 0, notes: ["#{name} isn't loaded on #{node()}."]}
  end

  ## Endpoints

  defp endpoint?(name) do
    function_exported?(name, :__sockets__, 0) and function_exported?(name, :config, 2) and
      function_exported?(name, :url, 0)
  end

  # An allow-list: endpoint config also holds secret_key_base, salts and
  # session options, which are never reported.
  defp endpoint_row(endpoint) do
    %{
      node: node(),
      endpoint: inspect(endpoint),
      url: endpoint.url(),
      server: endpoint.config(:server, Application.get_env(:phoenix, :serve_endpoints, false)),
      http: listener(endpoint.config(:http)),
      https: listener(endpoint.config(:https)),
      check_origin: endpoint.config(:check_origin),
      code_reloader: endpoint.config(:code_reloader, false),
      debug_errors: endpoint.config(:debug_errors, false),
      force_ssl: endpoint.config(:force_ssl) not in [nil, false],
      pubsub_server: endpoint.config(:pubsub_server),
      sockets: Enum.map(endpoint.__sockets__(), &socket_row/1)
    }
  end

  defp listener(opts) when is_list(opts),
    do: %{ip: ip(opts[:ip]), port: opts[:port]}

  defp listener(_disabled), do: nil

  # Bandit and Cowboy also take a Unix socket as `{:local, path}`.
  defp ip({:local, path}), do: "local:#{path}"

  defp ip(address) when is_tuple(address) do
    case :inet.ntoa(address) do
      {:error, _} -> inspect(address)
      ip -> to_string(ip)
    end
  end

  defp ip(address), do: address

  defp socket_row({path, module, _opts}), do: %{path: path, module: inspect(module)}

  ## Routes

  # `unreachable/1` and `segments_cover?/2` are adapted from `shadowed/1` and
  # `covers?/2` in otp_debug_mcp's lib/otp_debug_mcp/phoenix.ex
  # (https://github.com/ayarodionov/otp_debug_mcp), under its license:
  #
  # MIT License
  #
  # Copyright (c) 2026 Anatoly Rodionov
  #
  # Permission is hereby granted, free of charge, to any person obtaining a copy
  # of this software and associated documentation files (the "Software"), to deal
  # in the Software without restriction, including without limitation the rights
  # to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
  # copies of the Software, and to permit persons to whom the Software is
  # furnished to do so, subject to the following conditions:
  #
  # The above copyright notice and this permission notice shall be included in all
  # copies or substantial portions of the Software.
  #
  # THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
  # IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
  # FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
  # AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
  # LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  # OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
  # SOFTWARE.

  defp router?(module) do
    function_exported?(module, :__routes__, 0) and
      function_exported?(module, :__match_route__, 3)
  end

  # Phoenix matches routes in order, so a route is unreachable when an
  # earlier one matches every request it would. `__routes__/0` doesn't keep
  # host scopes, so a candidate counts only once Phoenix itself picks the
  # earlier route for a sample request on a host no host scope matches.
  defp unreachable(router) do
    routes = Enum.map(router.__routes__(), &{&1, segments(&1)})

    routes
    |> Enum.with_index()
    |> Enum.flat_map(fn {{route, segments}, index} ->
      routes
      |> Enum.take(index)
      |> Enum.find(fn {earlier, earlier_segments} ->
        earlier.verb in [:*, route.verb] and segments_cover?(earlier_segments, segments) and
          answers?(router, earlier, route, segments)
      end)
      |> case do
        nil -> []
        {earlier, _} -> [route_row(router, route, earlier)]
      end
    end)
  end

  defp segments(route) do
    segments = route.path |> String.split("/", trim: true) |> Enum.map(&segment/1)
    if Map.has_key?(route.metadata, :forward), do: segments ++ [:glob], else: segments
  end

  defp segment(":" <> name = segment), do: if(word?(name), do: :param, else: {:partial, segment})
  defp segment("*" <> name = segment), do: if(word?(name), do: :glob, else: {:partial, segment})

  defp segment(segment) do
    if String.contains?(segment, [":", "*"]),
      do: {:partial, segment},
      else: {:literal, segment}
  end

  defp word?(name), do: name =~ ~r/^\w+$/

  defp segments_cover?([:glob], _later), do: true
  defp segments_cover?([], []), do: true

  defp segments_cover?([earlier | earlier_rest], [later | later_rest]) when later != :glob,
    do: segment_covers?(earlier, later) and segments_cover?(earlier_rest, later_rest)

  defp segments_cover?(_earlier, _later), do: false

  defp segment_covers?(:param, _later), do: true
  defp segment_covers?({:literal, same}, {:literal, same}), do: true
  defp segment_covers?(_earlier, _later), do: false

  # Phoenix.Router.route_info/4 only matches; it runs no plug. Its answer
  # carries the route's metadata, such as a LiveView's module, so a later
  # route counts as served only when it differs from the earlier one there
  # too: two routes identical but for a host scope still look like one.
  defp answers?(router, earlier, route, segments) do
    method = if route.verb == :*, do: "GET", else: route.verb |> to_string() |> String.upcase()
    path = Enum.flat_map(segments, &sample_segment/1)

    case apply(Phoenix.Router, :route_info, [router, method, path, ""]) do
      %{route: path, plug: plug, plug_opts: plug_opts} = info ->
        {path, plug, plug_opts} == {earlier.path, earlier.plug, earlier.plug_opts} and
          Map.take(info, Map.keys(earlier.metadata)) == earlier.metadata

      :error ->
        false
    end
  end

  defp sample_segment({:literal, segment}), do: [segment]
  defp sample_segment(:param), do: ["phantom"]
  defp sample_segment({:partial, segment}), do: [Regex.replace(~r/[:*]\w+/, segment, "phantom")]
  defp sample_segment(:glob), do: []

  defp route_row(router, route, earlier) do
    route
    |> route_fields()
    |> Map.merge(%{node: node(), router: inspect(router), shadowed_by: route_fields(earlier)})
  end

  defp route_fields(route) do
    %{
      verb: route.verb |> to_string() |> String.upcase(),
      path: route.path,
      plug: route_plug(route),
      action: action(route.plug_opts)
    }
  end

  # A forward's or a plug's options can hold its config, so only a
  # controller action is reported.
  defp action(action) when is_atom(action), do: action
  defp action(_plug_opts), do: nil

  defp route_plug(%{metadata: %{phoenix_live_view: {view, _action, _opts, _session}}}),
    do: inspect(view)

  defp route_plug(route), do: inspect(route.plug)

  ## LiveViews

  defp sample_live_views(pids, 0), do: Enum.flat_map(pids, &live_view/1)

  defp sample_live_views(pids, window_ms) do
    first = pids |> Enum.flat_map(&live_view/1) |> Map.new(&{&1.pid, &1})
    Process.sleep(window_ms)

    for {pid, before} <- first,
        row <- live_view(pid),
        do: Map.put(row, :memory_delta, row.memory - before.memory)
  end

  defp live_view(pid) do
    case Process.info(pid, [{:dictionary, :"$process_label"}, :memory]) do
      [{_, {Phoenix.LiveView, view, _topic}}, {:memory, memory}] when is_atom(view) ->
        [%{pid: pid, view: inspect(view), memory: memory}]

      _ ->
        []
    end
  end

  defp view_row({view, processes}) do
    largest = Enum.max_by(processes, & &1.memory)

    row = %{
      node: node(),
      view: view,
      count: length(processes),
      memory: sum(processes, :memory),
      largest: Map.delete(largest, :view)
    }

    if Map.has_key?(largest, :memory_delta),
      do: Map.put(row, :memory_delta, sum(processes, :memory_delta)),
      else: row
  end

  # Measures the assigns of the largest process of the first few views, each
  # in a task of its own, so their state is copied there and dropped with it.
  # They all run at once, so however many don't answer, reading takes at most
  # half the node's time, leaving the rest for collecting.
  defp with_assigns(%{rows: rows} = result, opts) do
    {measured, rest} = Enum.split(rows, opts.max_assigns)
    timeout = div(opts.timeout, 2)

    measured =
      measured
      |> Task.async_stream(&put_assigns(&1, timeout),
        max_concurrency: max(length(measured), 1),
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, row} -> row end)

    %{result | rows: measured ++ rest}
  end

  # A task doesn't inherit its caller's priority.
  defp put_assigns(row, timeout) do
    Process.flag(:priority, :low)
    %{row | largest: Map.merge(row.largest, assigns(row.largest.pid, timeout))}
  end

  defp assigns(pid, timeout) do
    case :sys.get_state(pid, timeout) do
      %{socket: %{assigns: assigns}} when is_map(assigns) ->
        sizes =
          assigns
          |> Enum.map(fn {name, value} -> %{name: name, bytes: :erlang.external_size(value)} end)
          |> Enum.sort_by(& &1.bytes, :desc)
          |> Enum.take(10)

        %{assigns: sizes, assigns_bytes: :erlang.external_size(assigns)}

      _ ->
        %{assigns_error: "no LiveView socket in its state"}
    end
  catch
    :exit, {:timeout, _} -> %{assigns_error: "timed out reading its state"}
    :exit, _reason -> %{assigns_error: "could not read its state"}
  end

  ## Channels

  defp channel(pid) do
    case Process.info(pid, [{:dictionary, :"$process_label"}, :memory, :message_queue_len]) do
      [{_, {Phoenix.Channel, module, topic}}, {:memory, memory}, {:message_queue_len, queue}]
      when is_atom(module) ->
        [%{module: inspect(module), topic: topic, memory: memory, message_queue_len: queue}]

      _ ->
        []
    end
  end

  defp channel_row({module, channels}) do
    %{
      node: node(),
      module: module,
      count: length(channels),
      topics: channels |> Enum.uniq_by(& &1.topic) |> length(),
      memory: sum(channels, :memory),
      message_queue_len: sum(channels, :message_queue_len)
    }
  end

  ## PubSub

  # A Phoenix.PubSub is a Registry whose meta names it.
  defp pubsub?(name) do
    with pid when is_pid(pid) <- Process.whereis(name),
         {_, {:supervisor, Registry.Supervisor, _}} <-
           Process.info(pid, {:dictionary, :"$initial_call"}),
         {:ok, _adapter} <- Registry.meta(name, :pubsub) do
      true
    else
      _ -> false
    end
  end

  # A topic's variable part can be a secret, such as the session token in
  # phx.gen.auth's "users_sessions:" topics, so topics are grouped by what
  # `opts.mask_topic` shows of them.
  defp topics(pubsub, opts) do
    case Registry.count(pubsub) do
      count when count > opts.max_collect ->
        {[], ["#{inspect(pubsub)} has #{count} subscriptions, over max_collect: not counted."]}

      _count ->
        rows =
          pubsub
          |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
          |> Enum.frequencies()
          |> Enum.group_by(fn {topic, _subscribers} -> opts.mask_topic.(topic) end)
          |> Enum.map(fn {pattern, topics} -> topic_row(pubsub, pattern, topics) end)

        {rows, []}
    end
  end

  # Fails closed: a part stays only when it looks like a name, so IDs,
  # tokens, emails and anything unexpected show as "*".
  @name ~r/^[a-z][a-z_.\-]{0,31}$/

  @doc false
  def mask_topic(topic) when is_binary(topic),
    do: topic |> String.split(":") |> Enum.map_join(":", &mask_segment/1)

  def mask_topic(_topic), do: "*"

  defp mask_segment("phx-" <> _id), do: "*"
  defp mask_segment(segment), do: if(segment =~ @name, do: segment, else: "*")

  defp topic_row(pubsub, pattern, topics) do
    counts = Enum.map(topics, fn {_topic, subscribers} -> subscribers end)

    %{
      node: node(),
      pubsub: inspect(pubsub),
      topic: pattern,
      topics: length(topics),
      subscribers: Enum.sum(counts),
      max_subscribers: Enum.max(counts)
    }
  end

  ## Shared

  defp cap(items, max, what) do
    case Enum.split(items, max) do
      {kept, []} -> {kept, []}
      {kept, _} -> {kept, ["Looked at the first #{max} #{what} only."]}
    end
  end

  defp sum(rows, field), do: rows |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  defp finish(rows, opts, order_by, notes) do
    sorted = if order_by, do: Enum.sort_by(rows, &Map.fetch!(&1, order_by), :desc), else: rows
    %{rows: Enum.take(sorted, opts.limit), total: length(rows), notes: notes}
  end

  defp contains?(_value, nil), do: true
  defp contains?(value, filter) when is_binary(value), do: String.contains?(value, filter)
  defp contains?(value, filter), do: value |> inspect() |> String.contains?(filter)
end
