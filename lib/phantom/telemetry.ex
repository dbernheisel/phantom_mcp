defmodule Phantom.Telemetry do
  @moduledoc false
  # Builds and emits the events that say how a request, a task or an elicitation
  # went. `Phantom.Router` documents them.

  alias Phantom.Elicit
  alias Phantom.Request
  alias Phantom.ResourceTemplate
  alias Phantom.Session
  alias Phantom.Session.Relay
  alias Phantom.Tasks
  alias Phantom.Tool.JSONSchema

  @compile {:no_warn_undefined, [:otel_tracer, :otel_span]}

  @url_elicitation_required -32042

  @doc "What a request's events share: when it arrived, its span and its trace."
  def start_call(%Request{} = request) do
    request
    |> trace()
    |> Map.merge(%{
      started_at: System.monotonic_time(),
      span_context: make_ref(),
      task: nil,
      ended: false
    })
  end

  @doc "Record the task a request is about, which its response may leave out."
  def put_task(%Session{request: %Request{call: %{}}} = session, %Tasks{} = task),
    do: put_in(session.request.call.task, %{id: task.id, status: task.status})

  def put_task(session, _task), do: session

  @doc "Record that a request's `[:phantom, :dispatch, :exception]` is out, so it doesn't stop."
  def put_ended(%Request{call: %{}} = request), do: put_in(request.call.ended, true)

  @doc """
  Run a request's dispatch. This is `:telemetry.span/3`, except that a tool or a
  prompt is still running when it's dispatched, so `[:phantom, :dispatch, :stop]`
  waits for the response. A request that won't get one stops here.
  """
  def dispatch(router, [method, params, request, session], fun) do
    request = %{request | call: request.call || start_call(request)}

    metadata = %{
      method: method,
      params: Request.redact_params(method, params, router),
      request: request,
      session: session,
      trace_context: Request.trace_context(request)
    }

    :telemetry.execute(
      [:phantom, :dispatch, :start],
      %{monotonic_time: System.monotonic_time(), system_time: System.system_time()},
      Map.put(metadata, :telemetry_span_context, request.call.span_context)
    )

    try do
      fun.(request)
    catch
      kind, reason ->
        exception(request, session, kind, reason, __STACKTRACE__, metadata)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        if not answerable?(request), do: stop(request, session, payload(result), nil)
        result
    end
  end

  @doc "Whether a request gets a response, unlike a notification or a client's response."
  def answerable?(%Request{id: id, method: method}), do: not is_nil(id) and is_binary(method)

  defp payload({:reply, result, _session}), do: %{result: result}
  defp payload({:error, error, _session}), do: %{error: error}
  defp payload({:error, error}), do: %{error: error}
  defp payload(_result), do: %{}

  @doc """
  Emit `[:phantom, :dispatch, :exception]`. `metadata` is what the event has always
  had, so it wins over what `[:phantom, :dispatch, :stop]` has under the same key.
  """
  def exception(request, session, kind, reason, stacktrace, metadata) do
    execute(
      :exception,
      request,
      request
      |> call_metadata(session)
      |> Map.merge(%{
        outcome: :exception,
        error_code: if(kind == :error, do: Request.internal_error().code),
        error_message: nil,
        response_size: nil,
        task: nil
      })
      |> Map.merge(metadata)
      |> Map.merge(%{kind: kind, reason: reason, stacktrace: stacktrace})
    )
  end

  @doc """
  Emit `[:phantom, :dispatch, :stop]` for the response that
  `Phantom.Session.write_response/3` is sending, if it's sending one. The
  transport calls this once it has written the response, to pass its size.
  """
  def finish(%{finishing: {request, payload}, session: session} = state, response_size) do
    stop(request, session, payload, response_size)
    Map.delete(state, :finishing)
  end

  def finish(state, _response_size), do: state

  @doc "End a request whose response couldn't be encoded, or written as the client is gone."
  def unsent(%{finishing: {request, _payload}, session: session}, kind, reason, stacktrace) do
    if client_gone?(reason) do
      stop(request, session, :cancelled, nil)
    else
      # What can't be encoded is in the reason, and can hold a redacted value.
      {reason, stacktrace} = JSONSchema.redact_failure(kind, reason, stacktrace)
      metadata = %{request: request, session: session}
      exception(request, session, kind, reason, stacktrace, metadata)
    end

    # The process may be on its way to `Phantom.Session.terminate/2`, with the
    # state from before.
    send(self(), {:phantom_ended, request.id})
  end

  def unsent(_state, _kind, _reason, _stacktrace), do: :ok

  defp client_gone?({:shutdown, {:stream_closed, _reason}}), do: true
  defp client_gone?(reason), do: is_struct(reason, Bandit.TransportError)

  @doc """
  Emit `[:phantom, :dispatch, :stop]` for a request, unless the calling process was
  told that it ended.
  """
  def answered(%Request{id: id} = request, %{pid: relay} = session, payload) do
    receive do
      {:phantom_ended, ^id} -> :ok
      {Relay, ^relay, {:phantom_ended, ^id}} -> :ok
    after
      0 -> stop(request, session, payload, nil)
    end
  end

  # It ended in an exception, or was never dispatched, so it didn't start.
  defp stop(%{call: %{ended: true}}, _session, _payload, _response_size), do: :ok
  defp stop(%{call: nil}, _session, _payload, _response_size), do: :ok

  defp stop(request, session, payload, response_size) do
    execute(
      :stop,
      request,
      request
      |> call_metadata(session)
      |> Map.merge(%{
        outcome: outcome(payload),
        error_code: error_code(payload),
        error_message: error_message(payload),
        response_size: response_size,
        task: task(request, payload, session)
      })
    )
  end

  defp execute(event, %{call: call}, metadata) do
    now = System.monotonic_time()

    :telemetry.execute(
      [:phantom, :dispatch, event],
      %{duration: now - call.started_at, monotonic_time: now},
      Map.put(metadata, :telemetry_span_context, call.span_context)
    )
  end

  defp call_metadata(request, session) do
    request.call
    |> Map.take([:trace_id, :span_id, :parent_span_id, :trace_origin])
    |> Map.merge(%{
      method: request.method,
      name: name(request) || resource_name(request, session),
      params: params(request),
      request_id: request.id,
      session_id: session.id,
      mcp_session_id: copy(session.mcp_session_id),
      principal: copy(session.principal),
      client_info: client_info(request, session),
      protocol_version: protocol_version(request, session)
    })
  end

  defp outcome(:cancelled), do: :cancelled
  defp outcome(%{error: %{code: @url_elicitation_required}}), do: :input_required
  defp outcome(%{error: _error}), do: :jsonrpc_error

  defp outcome(%{result: %{} = result}) do
    cond do
      field(result, :resultType) in ["input_required", "inputRequired"] -> :input_required
      field(result, :isError) == true -> :tool_error
      true -> :ok
    end
  end

  defp outcome(_payload), do: :ok

  defp error_code(%{error: %{} = error}), do: field(error, :code)
  defp error_code(_payload), do: nil

  # What the client was told. A handler can answer with an error that isn't a map.
  defp error_message(%{error: error}) when is_binary(error), do: error

  defp error_message(%{error: %{} = error}) do
    message = field(error, :message)
    if is_binary(message), do: message
  end

  defp error_message(%{result: %{} = result}) do
    content = field(result, :content)

    if field(result, :isError) == true and is_list(content) do
      texts = for %{} = part <- content, text = field(part, :text), is_binary(text), do: text
      if texts != [], do: Enum.join(texts, "\n")
    end
  end

  defp error_message(_payload), do: nil

  # Handlers build results and errors with either kind of key.
  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp name(%{method: method, params: %{"name" => name}})
       when method in ["tools/call", "prompts/get"] and is_binary(name),
       do: name

  defp name(%{spec: %ResourceTemplate{uri_template: uri_template}}), do: uri_template
  defp name(_request), do: nil

  # The URI of an unknown resource is whatever the client sent, so only its scheme
  # groups with others.
  defp resource_name(%{params: %{"uri" => uri}}, session) do
    with true <- is_binary(uri),
         {:ok, %URI{scheme: scheme} = uri} when is_binary(scheme) <- URI.new(uri) do
      case Phantom.Router.match_resource(session.router, session, uri) do
        %ResourceTemplate{uri_template: uri_template} -> uri_template
        nil -> scheme <> "://"
      end
    else
      _ -> nil
    end
  end

  defp resource_name(_request, _session), do: nil

  # Stricter than `Phantom.Request.redact_params/3`, because these are for keeping.
  # A client's response has none.
  defp params(%{params: params}) when not is_map(params), do: nil

  defp params(request) do
    request.method
    |> Request.redact_params(request.params, request.router)
    |> Map.delete("_meta")
    |> Map.new(fn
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

  @no_trace_id String.duplicate("0", 32)
  @no_span_id String.duplicate("0", 16)

  # https://www.w3.org/TR/trace-context/#traceparent-header. A later version may
  # add fields after the ones of version 00.
  defp client_trace(%{meta: %{"traceparent" => traceparent}}) do
    with <<version::binary-size(2), ?-, trace_id::binary-size(32), ?-,
           parent_span_id::binary-size(16), ?-, flags::binary-size(2), rest::binary>> <-
           traceparent,
         true <- rest == "" or (version != "00" and String.starts_with?(rest, "-")),
         true <- version != "ff" and hex?(version) and hex?(flags),
         true <- trace_id != @no_trace_id and hex?(trace_id),
         true <- parent_span_id != @no_span_id and hex?(parent_span_id) do
      {copy(trace_id), copy(parent_span_id)}
    else
      _ -> nil
    end
  end

  defp client_trace(_request), do: nil

  defp hex?(<<char, rest::binary>>) when char in ?0..?9 or char in ?a..?f, do: hex?(rest)
  defp hex?(rest), do: rest == ""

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
        session_id: session.id,
        mcp_session_id: copy(session.mcp_session_id)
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
        mcp_session_id: copy(session.mcp_session_id),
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
