defmodule Phantom.Dashboard.History.Capture do
  @moduledoc false
  # Records Phantom's telemetry events in the history. `Phantom.Dashboard.History`
  # documents what it stores.
  #
  # The store keeps entries as they are, so an entry takes each field by name, and
  # nothing else an event holds reaches it. Handlers run in the process that emits
  # the event, so `handle_event/4` only builds the entry, and
  # `Phantom.Dashboard.History.Recorder` calls the store. `:telemetry` detaches a
  # handler that raises, so it never does.

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.Request
  alias Phantom.Tool
  alias Phantom.Webhook

  @events [
    [:phantom, :dispatch, :stop],
    [:phantom, :dispatch, :exception],
    [:phantom, :task, :sent],
    [:phantom, :elicitation, :requested],
    [:phantom, :elicitation, :resolved],
    [:phantom, :a2a, :dispatch, :stop],
    [:phantom, :a2a, :dispatch, :exception],
    [:phantom, :a2a, :push, :stop],
    [:phantom, :a2a, :push, :exception]
  ]

  @calls ["tools/call", "prompts/get", "resources/read"]

  def attach(recorder),
    do: :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, recorder)

  def detach, do: :telemetry.detach(__MODULE__)

  def handle_event(event, measurements, meta, recorder) do
    with write when is_function(write) <- capture(event, measurements, meta),
         do: Recorder.write(recorder, event, write)

    :ok
  catch
    kind, reason -> Recorder.log_failure(event, error_class(kind, reason, __STACKTRACE__))
  end

  defp capture([:phantom, :dispatch, _last], %{duration: duration}, %{method: method} = meta)
       when method in @calls do
    if is_nil(meta.request_id),
      do: nil,
      else: meta |> call(duration) |> Map.merge(failure(meta)) |> record()
  end

  defp capture([:phantom, :dispatch, _last], _measurements, _meta), do: nil

  defp capture([:phantom, :task, :sent], _measurements, meta) do
    record(%{
      at: now(),
      method: "notifications/tasks",
      name: nil,
      session_id: meta.session_id,
      task_id: meta.task_id,
      task_status: meta.status,
      trace_id: meta.trace_id,
      trace_origin: meta.trace_origin
    })
  end

  defp capture([:phantom, :elicitation, :requested], _measurements, meta) do
    put_asks_client(meta)

    elicitation = %{
      id: meta.elicitation_id,
      requested_at: now(),
      expires_at: meta.expires_at && DateTime.to_unix(meta.expires_at, :microsecond),
      resolved_at: nil,
      outcome: nil,
      mode: meta.mode,
      message: meta.message,
      fields: Enum.map(meta.fields, & &1.name),
      url_host: meta.url_host,
      name: meta.call[:name],
      request_id: meta.call[:request_id],
      session_id: meta.session_id,
      client_name: meta.client_info[:name],
      client_version: meta.client_info[:version],
      protocol_version: meta.protocol_version,
      trace_id: meta.trace_id,
      trace_origin: meta.trace_origin
    }

    write(&History.record_elicitation/1, [elicitation])
  end

  defp capture([:phantom, :elicitation, :resolved], _measurements, meta) do
    resolution = %{outcome: meta.outcome, resolved_at: now()}
    write(&History.resolve_elicitation/2, [meta.elicitation_id, resolution])
  end

  # Nothing in an A2A message can be marked as sensitive, so none of it is stored.
  defp capture([:phantom, :a2a, :dispatch, _last], %{duration: duration}, meta) do
    %{at: now(), method: meta.method, name: meta.agent_id, duration_us: microseconds(duration)}
    |> Map.merge(a2a_outcome(meta))
    |> record()
  end

  # A webhook's URL can hold a token.
  defp capture([:phantom, :a2a, :push, _last], %{duration: duration}, meta) do
    %{
      at: now(),
      method: "a2a/push",
      name: URI.parse(meta.url).host,
      duration_us: microseconds(duration),
      task_id: meta.task_id,
      config_id: meta.config_id
    }
    |> Map.merge(push_outcome(meta))
    |> record()
  end

  defp call(meta, duration) do
    params = params(meta)

    %{
      at: now(),
      method: meta.method,
      name: meta.name,
      params: params,
      request_size: params && params |> JSON.encode_to_iodata!() |> IO.iodata_length(),
      response_size: meta.response_size,
      duration_us: microseconds(duration),
      outcome: meta.outcome,
      error_code: meta.error_code,
      session_id: meta.session_id,
      client_name: meta.client_info[:name],
      client_version: meta.client_info[:version],
      protocol_version: meta.protocol_version,
      task_id: meta.task[:id],
      task_status: meta.task[:status],
      trace_id: meta.trace_id,
      span_id: meta.span_id,
      parent_span_id: meta.parent_span_id,
      trace_origin: meta.trace_origin
    }
  end

  # The parameters in a URI can't be marked as sensitive, so its template stands in
  # for it. Both events can hold the URI itself.
  defp params(%{method: "resources/read", name: name}), do: %{"uri" => name}

  # When a handler raises, the event's `params` are the arguments it was given, and
  # a client's answer to an elicitation can be among them, so these are the request's.
  defp params(%{outcome: :exception, request: request}) do
    case Request.redact_params(request.method, request.params, request.router) do
      %{} = params -> Map.take(params, ["name", "arguments"])
      _malformed -> nil
    end
  end

  defp params(%{params: %{} = params}),
    do: Map.take(params, ["name", "arguments", "requestState", "inputResponses"])

  defp params(_meta), do: nil

  defp failure(%{outcome: :exception} = meta) do
    %{
      error_class: error_class(meta.kind, meta.reason, meta.stacktrace),
      error_message: error_message(meta),
      stacktrace: Enum.map(meta.stacktrace, &frame/1)
    }
  end

  defp failure(_meta), do: %{}

  def error_class(:error, %Plug.Conn.WrapperError{} = wrapper, _stacktrace),
    do: error_class(wrapper.kind, wrapper.reason, wrapper.stack)

  def error_class(:error, reason, stacktrace),
    do: inspect(Exception.normalize(:error, reason, stacktrace).__struct__)

  def error_class(kind, _reason, _stacktrace), do: Atom.to_string(kind)

  # Only a message the handler wrote, with `raise "text"`: a `KeyError`, for one,
  # prints the map it looked in, which can be the session's. And only for a tool that
  # was given nothing sensitive, as its text can still hold what it was given.
  defp error_message(%{reason: %RuntimeError{message: message}, method: "tools/call"} = meta) do
    if redacts?(meta.request.spec) or asks_client?(meta), do: nil, else: message
  end

  defp error_message(_meta), do: nil

  defp redacts?(%Tool{input_schema: nil}), do: false
  defp redacts?(%Tool{input_schema: %{redacted: redacted}}), do: redacted != %{}
  defp redacts?(_unknown), do: true

  defp asks_client?(%{request: %{params: %{"inputResponses" => _answers}}}), do: true
  defp asks_client?(%{name: name}), do: :persistent_term.get({__MODULE__, :asks, name}, false)

  # From its first question on, a tool's messages could hold a client's answer. The
  # history can drop the question before its handler raises, and the handler can ask
  # from another process, so this is kept apart, for as long as the node runs. There's
  # one for each tool or prompt that asks.
  defp put_asks_client(%{call: %{name: name}}) when is_binary(name),
    do: :persistent_term.put({__MODULE__, :asks, copy(name)}, true)

  defp put_asks_client(_meta), do: :ok

  # Without the frame's arguments, which are there instead of its arity.
  defp frame({module, function, arity, location}),
    do: %{module: module, function: function, arity: arity(arity), line: location[:line]}

  defp frame({function, _arity, location}) do
    info = Function.info(function)

    %{module: info[:module], function: info[:name], arity: info[:arity], line: location[:line]}
  end

  defp arity(arguments) when is_list(arguments), do: length(arguments)
  defp arity(arity), do: arity

  defp a2a_outcome(%{result: {:error, %{code: code}}}),
    do: %{outcome: :jsonrpc_error, error_code: code}

  defp a2a_outcome(%{result: _answer_or_stream}), do: %{outcome: :ok, error_code: nil}
  defp a2a_outcome(meta), do: a2a_exception(meta)

  defp push_outcome(%{result: :ok}), do: %{outcome: :ok, error_code: nil, error_class: nil}

  defp push_outcome(%{result: {:error, reason} = result}) do
    %{
      outcome: :delivery_failed,
      error_code: http_status(reason),
      error_class: Atom.to_string(Webhook.error_category(result))
    }
  end

  defp push_outcome(meta), do: a2a_exception(meta)

  defp a2a_exception(meta) do
    %{
      outcome: :exception,
      error_code: nil,
      error_class: error_class(meta.kind, meta.reason, meta.stacktrace),
      stacktrace: Enum.map(meta.stacktrace, &frame/1)
    }
  end

  defp http_status({:status, status}), do: status
  defp http_status(_reason), do: nil

  defp record(entry), do: write(&History.record/1, [entry])

  defp write(function, arguments) do
    arguments = copy(arguments)
    fn -> apply(function, arguments) end
  end

  # A string decoded from a request refers to the request's whole body, and would
  # keep it in memory for as long as the entry.
  defp copy(string) when is_binary(string), do: :binary.copy(string)
  defp copy(list) when is_list(list), do: Enum.map(list, &copy/1)

  defp copy(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {copy(key), copy(value)} end)

  defp copy(other), do: other

  defp now, do: System.system_time(:microsecond)
  defp microseconds(duration), do: System.convert_time_unit(duration, :native, :microsecond)
end
