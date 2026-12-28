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

  alias Phantom.A2A
  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Recorder
  alias Phantom.Dashboard.HistoryReader
  alias Phantom.Request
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
    [:phantom, :a2a, :push, :exception],
    [:phantom, :a2a, :push, :dropped]
  ]

  @rejected [:phantom, :plug, :request, :rejected]

  @calls ["tools/call", "prompts/get", "resources/read"]

  # Longer than any method that Phantom has. A client can send any string as one.
  @method_length 100

  # A tool can answer with an error as long as it wants.
  @max_error_bytes 10_000

  def attach(recorder) do
    events = if History.auth_failures?(), do: [@rejected | @events], else: @events
    :telemetry.attach_many(__MODULE__, events, &__MODULE__.handle_event/4, recorder)
  end

  def detach, do: :telemetry.detach(__MODULE__)

  @doc "The methods whose requests are recorded as calls."
  def calls, do: @calls

  @doc "The event of a request that was turned away."
  def rejected, do: @rejected

  @doc """
  Since when this node records an event, by default calls, in microseconds of system time, or
  nil when it doesn't.
  """
  def recording_since(event \\ [:phantom, :dispatch, :stop]) do
    Enum.find_value(:telemetry.list_handlers(event), fn
      %{id: __MODULE__, config: {_recorder, _counts, since}} -> since
      _another -> nil
    end)
  end

  def handle_event(event, measurements, meta, recorder) do
    with write when is_function(write) <- capture(event, measurements, meta),
         do: Recorder.write(recorder, event, kind(event, meta), write)

    :ok
  catch
    kind, reason -> Recorder.log_failure(event, error_class(kind, reason, __STACKTRACE__))
  end

  defp kind(@rejected, _meta), do: :auth_failure

  defp kind([:phantom, :dispatch, _last], %{method: method}) when method not in @calls,
    do: :request

  defp kind(_event, _meta), do: :call

  defp capture([:phantom, :dispatch, _last], %{duration: duration}, %{method: method} = meta)
       when method in @calls do
    if meta.request_id do
      entry = meta |> call(duration) |> Map.merge(failure(meta))
      write(&record_call/2, [entry, started_task(entry)])
    end
  end

  # Its kind keeps the many polls of a task from pushing the calls out.
  defp capture([:phantom, :dispatch, last], %{duration: duration}, meta) do
    entry = if meta.request_id, do: request(meta, duration)
    task = if last == :stop, do: polled_task(meta)
    if entry || task, do: write(&record_call/2, [entry, task])
  end

  defp capture([:phantom, :task, :sent], _measurements, meta) do
    entry = %{
      at: now(),
      method: "notifications/tasks",
      name: nil,
      session_id: meta[:mcp_session_id] || meta.session_id,
      mcp_session_id: meta[:mcp_session_id],
      task_id: meta.task_id,
      task_status: meta.status,
      trace_id: meta.trace_id,
      trace_origin: meta.trace_origin
    }

    write(&record_call/2, [entry, sent_task(entry)])
  end

  defp capture([:phantom, :elicitation, :requested], _measurements, meta) do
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
      session_id: meta[:mcp_session_id] || meta.session_id,
      mcp_session_id: meta[:mcp_session_id],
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

  # An application emits it too, for what it refuses itself, and can put anything in it.
  defp capture(@rejected, _measurements, %{reason: reason} = meta) when is_atom(reason) do
    auth_failure = %{
      kind: :auth_failure,
      at: now(),
      reason: reason,
      status: if(is_integer(meta[:status]), do: meta[:status]),
      path: if(is_binary(meta[:path]), do: meta[:path]),
      origin: if(reason == :origin_not_allowed and is_binary(meta[:origin]), do: meta[:origin])
    }

    write(&History.record/1, [auth_failure])
  end

  # Nothing in an A2A message can be marked as sensitive, so none of it is stored.
  defp capture([:phantom, :a2a, :dispatch, _last], %{duration: duration}, meta) do
    %{
      at: now(),
      method: meta.method,
      name: meta.agent_id,
      agent_id: meta.agent_id,
      duration_us: microseconds(duration)
    }
    |> Map.merge(a2a_outcome(meta))
    |> record()
  end

  defp capture([:phantom, :a2a, :push, :dropped], _measurements, meta) do
    meta
    |> push()
    |> Map.merge(%{outcome: :dropped, error_class: Atom.to_string(meta.reason)})
    |> record()
  end

  defp capture([:phantom, :a2a, :push, _last], %{duration: duration}, meta) do
    meta
    |> push()
    |> Map.merge(%{
      duration_us: microseconds(duration),
      attempt: meta.attempt,
      retries_left: meta.retries_left
    })
    |> Map.merge(push_outcome(meta))
    |> record()
  end

  # A webhook's URL can hold a token, and an update what its agent answered.
  defp push(meta) do
    %{
      at: now(),
      method: "a2a/push",
      name: URI.parse(meta.url).host,
      task_id: meta.task_id,
      config_id: meta.config_id,
      update: kind_of_update(meta.event)
    }
  end

  defp kind_of_update(%A2A.StatusUpdate{}), do: :status
  defp kind_of_update(%A2A.ArtifactUpdate{}), do: :artifact
  defp kind_of_update(%A2A.Task{}), do: :task
  defp kind_of_update(%A2A.Message{}), do: :message
  defp kind_of_update(_another), do: nil

  defp call(meta, duration) do
    params = params(meta)
    size = params && params |> JSON.encode_to_iodata!() |> IO.iodata_length()
    meta |> answered(duration) |> Map.merge(%{params: params, request_size: size})
  end

  # Without its params: of these methods, only some of what they hold is known to be safe.
  defp request(meta, duration) do
    meta
    |> answered(duration)
    |> Map.merge(failure(meta))
    |> Map.merge(%{kind: :request, method: String.slice(meta.method, 0, @method_length)})
  end

  defp answered(meta, duration) do
    %{
      at: now(),
      method: meta.method,
      name: meta.name,
      response_size: meta.response_size,
      duration_us: microseconds(duration),
      outcome: meta.outcome,
      error_code: meta.error_code,
      session_id: meta[:mcp_session_id] || meta.session_id,
      mcp_session_id: meta[:mcp_session_id],
      principal: meta[:principal],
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

  defp started_task(%{task_id: nil}), do: nil

  defp started_task(entry),
    do: Map.merge(sent_task(entry), %{name: entry.name, started_at: entry.at})

  defp polled_task(%{method: "tasks/get", task: %{id: id, status: status}}) do
    at = now()
    %{id: id, status: status, sent_at: at, asked_at: at}
  end

  defp polled_task(_meta), do: nil

  defp sent_task(entry),
    do: %{id: entry.task_id, status: entry.task_status, sent_at: entry.at}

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

  # A handler can put anything it was given in an exception's text, such as a client's
  # answer or the session, so that isn't stored.
  defp failure(%{outcome: :exception} = meta) do
    %{
      error_class: error_class(meta.kind, meta.reason, meta.stacktrace),
      stacktrace: Enum.map(meta.stacktrace, &frame/1)
    }
  end

  # Nothing marks what's sensitive in it, so an application has to turn this on.
  defp failure(%{error_message: "" <> message}) do
    if History.error_messages?(),
      do: %{error_message: HistoryReader.cut(message, @max_error_bytes)},
      else: %{}
  end

  defp failure(_meta), do: %{}

  def error_class(:error, %Plug.Conn.WrapperError{} = wrapper, _stacktrace),
    do: error_class(wrapper.kind, wrapper.reason, wrapper.stack)

  def error_class(:error, reason, stacktrace),
    do: inspect(Exception.normalize(:error, reason, stacktrace).__struct__)

  def error_class(kind, _reason, _stacktrace), do: Atom.to_string(kind)

  # Without the frame's arguments, which are there instead of its arity.
  defp frame({module, function, arity, location}) do
    %{
      module: module,
      function: function,
      arity: arity(arity),
      file: file(location[:file]),
      line: location[:line]
    }
  end

  defp frame({function, _arity, location}) do
    info = Function.info(function)

    %{
      module: info[:module],
      function: info[:name],
      arity: info[:arity],
      file: file(location[:file]),
      line: location[:line]
    }
  end

  defp file(nil), do: nil
  defp file(file), do: to_string(file)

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

  defp record_call(entry, nil), do: History.record(entry)
  defp record_call(nil, task), do: History.record_task(task)

  defp record_call(entry, task),
    do: with(:ok <- History.record(entry), do: History.record_task(task))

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
