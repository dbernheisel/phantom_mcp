defmodule Phantom.Telemetry do
  @moduledoc false
  # Builds and emits the events that say how a request, a task or an elicitation
  # went. `Phantom.Router` documents them.

  alias Phantom.Elicit
  alias Phantom.Request
  alias Phantom.ResourceTemplate
  alias Phantom.Session
  alias Phantom.Tasks
  alias Phantom.Tool.JSONSchema

  @compile {:no_warn_undefined, [:otel_tracer, :otel_span]}

  @url_elicitation_required -32042

  @doc "When a request arrived, and its trace."
  def start_call(%Request{} = request) do
    request
    |> trace()
    |> Map.merge(%{started_at: System.monotonic_time(), failure: nil, task: nil, asked: false})
  end

  @doc "Record that a request's handler asked the client something."
  def put_asked(%Request{call: %{}} = request), do: put_in(request.call.asked, true)

  @doc "Record the task a request is about, which its response may leave out."
  def put_task(%Session{request: %Request{call: %{}}} = session, %Tasks{} = task),
    do: put_in(session.request.call.task, %{id: task.id, status: task.status})

  def put_task(session, _task), do: session

  @doc "Record the failure that a request's error response stands for."
  def put_failure(%Request{call: %{}} = request, kind, reason, stacktrace),
    do: put_in(request.call.failure, unwrap(kind, reason, stacktrace))

  # `Plug.Router` wraps what a resource raises, with the conn.
  defp unwrap(_kind, %Plug.Conn.WrapperError{} = wrapper, _stacktrace),
    do: {wrapper.kind, wrapper.reason, wrapper.stack}

  defp unwrap(kind, reason, stacktrace), do: {kind, reason, stacktrace}

  @doc """
  Emit `[:phantom, :dispatch, :finished]` for the response that
  `Phantom.Session.write_response/3` is sending, if it's sending one. The
  transport calls this once it has encoded the response, to pass its size.
  """
  def finish(%{finishing: {request, payload}, session: session} = state, response_size) do
    :telemetry.execute(
      [:phantom, :dispatch, :finished],
      %{duration: System.monotonic_time() - request.call.started_at},
      finished_metadata(request, payload, session, response_size)
    )

    Map.delete(state, :finishing)
  end

  def finish(state, _response_size), do: state

  defp finished_metadata(request, payload, session, response_size) do
    uri = recorded_uri(request, session)

    request
    |> failure_metadata(uri)
    |> Map.merge(Map.take(request.call, [:trace_id, :span_id, :parent_span_id, :trace_origin]))
    |> Map.merge(%{
      method: request.method,
      name: name(request) || uri,
      params: params(request, uri),
      outcome: outcome(request, payload),
      error_code: error_code(payload),
      request_id: request.id,
      session_id: session.id,
      client_info: client_info(request, session),
      protocol_version: protocol_version(request, session),
      response_size: response_size,
      task: task(request, payload, session)
    })
  end

  defp outcome(%{call: %{failure: {_kind, _reason, _stacktrace}}}, _payload), do: :exception
  defp outcome(_request, %{error: %{code: @url_elicitation_required}}), do: :input_required
  defp outcome(_request, %{error: _error}), do: :jsonrpc_error

  defp outcome(_request, %{result: %{} = result}) do
    cond do
      field(result, :resultType) in ["input_required", "inputRequired"] -> :input_required
      field(result, :isError) == true -> :tool_error
      true -> :ok
    end
  end

  defp outcome(_request, _payload), do: :ok

  defp error_code(%{error: %{} = error}), do: field(error, :code)
  defp error_code(_payload), do: nil

  # Handlers build results and errors with either kind of key.
  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  # What a handler raises can hold the parameters of a resource's URI, or the
  # client's answer to an elicitation. The arguments in a stacktrace can also hold
  # the whole session.
  defp failure_metadata(%{call: %{failure: {kind, reason, stacktrace}} = call} = request, uri) do
    {redacted, stacktrace} = JSONSchema.redact_failure(kind, reason, stacktrace)
    params = request.params
    redact? = call.asked or params["uri"] != uri or is_map_key(params, "inputResponses")

    %{kind: kind, reason: if(redact?, do: redacted, else: reason), stacktrace: stacktrace}
  end

  defp failure_metadata(_request, _uri), do: %{}

  defp name(%{method: method, params: %{"name" => name}})
       when method in ["tools/call", "prompts/get"] and is_binary(name),
       do: name

  defp name(%{spec: %ResourceTemplate{uri_template: uri_template}}), do: uri_template
  defp name(_request), do: nil

  # `redact: true` can't mark a part of a URI, so its template stands in for it.
  # The URI of an unknown resource is whatever the client sent.
  defp recorded_uri(%{params: %{"uri" => uri}}, session) do
    with :error <- Phantom.Router.resolve_resource(session.router, session, uri),
         true <- is_binary(uri),
         {:ok, %URI{scheme: scheme}} when is_binary(scheme) <- URI.new(uri) do
      scheme <> "://"
    else
      {:ok, {_uri, _params, %ResourceTemplate{uri_template: uri_template}}} -> uri_template
      _ -> nil
    end
  end

  defp recorded_uri(_request, _session), do: nil

  # Stricter than `Phantom.Request.redact_params/3`, because these are for keeping.
  defp params(request, uri) do
    request.method
    |> Request.redact_params(request.params, request.router)
    |> Map.delete("_meta")
    |> Map.new(fn
      {"uri", _uri} -> {"uri", uri}
      {"requestState", _token} -> {"requestState", JSONSchema.mask()}
      {"inputResponses", responses} -> {"inputResponses", mask_answers(responses)}
      {"delivery", delivery} -> {"delivery", mask_delivery(delivery)}
      param -> param
    end)
  end

  # A webhook's URL can hold a token, like an elicitation's.
  defp mask_delivery(%{} = delivery) do
    Map.new(delivery, fn
      {"mode", mode} -> {"mode", mode}
      {"url", url} when is_binary(url) -> {"url", url_host(url)}
      {key, _value} -> {key, JSONSchema.mask()}
    end)
  end

  defp mask_delivery(_delivery), do: JSONSchema.mask()

  defp mask_answers(%{} = responses),
    do: Map.new(responses, fn {key, response} -> {key, mask_answer(response)} end)

  defp mask_answers(_responses), do: JSONSchema.mask()

  defp mask_answer(%{"action" => action} = answer) when map_size(answer) == 1,
    do: %{"action" => action}

  defp mask_answer(%{"action" => action}),
    do: %{"action" => action, "content" => JSONSchema.mask()}

  defp mask_answer(_answer), do: JSONSchema.mask()

  defp task(%{method: "tasks/" <> _}, %{result: _}, %{request: %{call: %{task: task}}}), do: task
  defp task(%{method: "tools/call"}, %{result: result}, _session), do: Tasks.created(result)
  defp task(_request, _payload, _session), do: nil

  # The strings are copied, as a decoded one holds the whole request's body.
  defp client_info(request, session) do
    info =
      if Request.modern?(request), do: Request.client_info(request), else: session.client_info

    case info do
      %{"name" => name} when is_binary(name) ->
        %{name: copy(name), version: copy(info["version"])}

      _ ->
        nil
    end
  end

  defp protocol_version(request, session),
    do: copy(Request.protocol_version(request) || session.protocol_version)

  defp copy(string) when is_binary(string), do: :binary.copy(string)
  defp copy(_other), do: nil

  # A span ID only means something in its own trace, so the current span is
  # Phantom's own only when there's no client's trace or it's part of it.
  defp trace(request) do
    case {client_trace(request), current_span()} do
      {{trace_id, parent_span_id}, {trace_id, span_id}} ->
        trace(:client, trace_id, span_id, parent_span_id)

      {{trace_id, parent_span_id}, _other_span} ->
        trace(:client, trace_id, random_hex(8), parent_span_id)

      {nil, {trace_id, span_id}} ->
        trace(:opentelemetry, trace_id, span_id, nil)

      {nil, nil} ->
        trace(:generated, random_hex(16), random_hex(8), nil)
    end
  end

  defp trace(origin, trace_id, span_id, parent_span_id) do
    %{
      trace_origin: origin,
      trace_id: trace_id,
      span_id: span_id,
      parent_span_id: parent_span_id
    }
  end

  # https://www.w3.org/TR/trace-context/#traceparent-header. A later version may
  # add fields after the ones of version 00.
  defp client_trace(%{meta: %{"traceparent" => traceparent}}) when is_binary(traceparent) do
    with [version, trace_id, parent_span_id, rest] <-
           Regex.run(
             ~r/\A(?!ff)([0-9a-f]{2})-(?!0{32})([0-9a-f]{32})-(?!0{16})([0-9a-f]{16})-[0-9a-f]{2}(\z|-)/,
             traceparent,
             capture: :all_but_first
           ),
         true <- version != "00" or rest == "" do
      {copy(trace_id), copy(parent_span_id)}
    else
      _ -> nil
    end
  end

  defp client_trace(_request), do: nil

  # Whatever made a span current has loaded this module, so there's no need to
  # look for it.
  defp current_span do
    if function_exported?(:otel_tracer, :current_span_ctx, 0) do
      span = :otel_tracer.current_span_ctx()

      if :otel_span.is_valid(span),
        do: {:otel_span.hex_trace_id(span), :otel_span.hex_span_id(span)}
    end
  end

  defp random_hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc "Emit `[:phantom, :task, :sent]` for a task's state pushed on a subscription."
  def task_sent(%Tasks{} = task, %Session{} = session, subscription_id) do
    :telemetry.execute(
      [:phantom, :task, :sent],
      %{system_time: System.system_time()},
      Map.merge(call_trace(session.requests[subscription_id]), %{
        task_id: task.id,
        status: task.status,
        session_id: session.id
      })
    )
  end

  defp call_trace(%Request{call: %{} = call}), do: Map.take(call, [:trace_id, :trace_origin])
  defp call_trace(_request), do: %{trace_id: nil, trace_origin: nil}

  @doc """
  What the events of an elicitation say about it. `wait` is how long its handler
  waits, which can be longer than the `timeout` it asked for.
  """
  def elicitation(%Session{request: request} = session, %Elicit{} = elicitation, timeout, wait) do
    metadata =
      Map.merge(call_trace(request), %{
        mode: elicitation.mode,
        message: elicitation.message,
        fields:
          for(
            %{name: name, type: type} <- elicitation.requested_schema || [],
            do: %{name: name, type: type}
          ),
        url_host: url_host(elicitation.url),
        timeout_ms: timeout,
        expires_at: expires_at(wait),
        call: request && %{request_id: request.id, name: name(request)},
        session_id: session.id,
        client_info: client_info(request, session),
        protocol_version: protocol_version(request, session)
      })

    %{ref: make_ref(), started_at: System.monotonic_time(), metadata: metadata}
  end

  defp url_host(nil), do: nil

  defp url_host(url) do
    case URI.new(url) do
      {:ok, %URI{host: host}} -> host
      {:error, _part} -> nil
    end
  end

  defp expires_at(:infinity), do: nil
  defp expires_at(wait), do: DateTime.add(DateTime.utc_now(), wait, :millisecond)

  @doc "Emit `[:phantom, :elicitation, :requested]`."
  def elicitation_requested(elicitation, id) do
    :telemetry.execute(
      [:phantom, :elicitation, :requested],
      %{system_time: System.system_time()},
      Map.put(elicitation.metadata, :elicitation_id, id)
    )
  end

  @doc "Emit `[:phantom, :elicitation, :resolved]`, from the process that waited."
  def elicitation_resolved(elicitation, id, result) do
    :telemetry.execute(
      [:phantom, :elicitation, :resolved],
      %{duration: System.monotonic_time() - elicitation.started_at},
      %{elicitation_id: id, outcome: elicitation_outcome(result)}
    )
  end

  defp elicitation_outcome({:ok, %{"action" => "accept"}}), do: :accepted
  defp elicitation_outcome({:ok, %{"action" => "decline"}}), do: :declined
  defp elicitation_outcome({:ok, %{"action" => "cancel"}}), do: :cancelled
  defp elicitation_outcome(:timeout), do: :timeout
  defp elicitation_outcome(_error), do: :error
end
