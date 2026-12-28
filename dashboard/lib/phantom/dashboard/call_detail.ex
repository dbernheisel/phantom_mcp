defmodule Phantom.Dashboard.CallDetail do
  @moduledoc false
  # What Calls and Session trace both show of a call, as `CallReader.detail/1` has it.
  use Phoenix.Component

  import Phantom.Dashboard.Components, only: [count: 3]

  alias Phantom.Dashboard.History

  @masked "**redacted**"

  # What Phantom calls each JSON-RPC error. A handler can answer with others.
  @error_names %{
    -32700 => "Parse error",
    -32603 => "Internal error",
    -32602 => "Invalid params",
    -32601 => "Method not found",
    -32600 => "Invalid request",
    -32027 => "Callback endpoint error",
    -32026 => "Unsupported",
    -32025 => "Resource exhausted",
    -32024 => "Forbidden",
    -32023 => "Not found",
    -32022 => "Unsupported protocol version",
    -32021 => "Missing client capability",
    -32020 => "Header mismatch",
    -32002 => "Resource not found"
  }

  @doc "The request, with its masked values marked."
  attr :call, :map, required: true

  def request(assigns) do
    ~H"""
    <h3>
      Request{if @call.request_size, do: ", #{count(@call.request_size, "byte", "bytes")}"}
    </h3>
    <pre><%= for part <- Regex.split(~r/\*\*redacted\*\*/, @call.request, include_captures: true) do %><mark :if={part == masked()}>{part}</mark>{if part != masked(), do: part}<% end %></pre>
    <p :if={@call.method == "resources/read"} class="fine">
      This is the resource's template. The values in its URI are never stored, since
      <code>redact: true</code> can't mark part of a URI.
    </p>
    """
  end

  @doc "The exception and its stack trace, if it has one."
  attr :call, :map, required: true

  def exception(assigns) do
    ~H"""
    <%= if @call.stacktrace != [] do %>
      <h3>Exception</h3>
      <pre>{Enum.join(["** (#{@call.error_class})" | @call.stacktrace], "\n  ")}</pre>
      <p class="fine">
        An exception's text is never stored, since it can quote what the client sent.
      </p>
    <% end %>
    """
  end

  @doc "The text of the error that the client got, or how to record it."
  attr :call, :map, required: true

  def error_message(%{call: %{outcome: outcome}} = assigns)
      when outcome in [:tool_error, :jsonrpc_error] do
    assigns = assign(assigns, off?: not History.error_messages?())

    ~H"""
    <h3 :if={@call.error_message}>Error</h3>
    <pre :if={@call.error_message}>{@call.error_message}</pre>
    <p :if={!@call.error_message and @off?} class="fine">
      The error's text isn't recorded. To record it from now on, add <code>error_messages: true</code>
      beside <code>capture: true</code>. Nothing in it is masked.
    </p>
    """
  end

  def error_message(assigns), do: ~H""

  @doc "The first line of the error's text, or nil."
  def first_line(%{error_message: "" <> message}),
    do: message |> String.split("\n", trim: true) |> List.first()

  def first_line(_call), do: nil

  defp masked, do: @masked

  @doc """
  How a call failed, in a few words.

      iex> Phantom.Dashboard.CallDetail.in_short(%{outcome: :exception, error_class: "MyApp.GatewayError"})
      "GatewayError"
  """
  def in_short(%{outcome: :exception, error_class: class}) when is_binary(class),
    do: class |> String.split(".") |> List.last()

  def in_short(%{outcome: :exception}), do: "Exception"
  def in_short(%{outcome: :tool_error}), do: "Tool error"
  def in_short(%{error_code: nil}), do: "Protocol error"
  def in_short(%{error_code: code}), do: error_name(code)

  @doc "How a call ended, in a few words, or nil when that wasn't recorded."
  def outcome(%{outcome: nil}), do: nil
  def outcome(%{outcome: :exception}), do: "Exception"

  def outcome(%{outcome: :ok, method: "tasks/get", task_status: status}) when status != nil,
    do: "OK, #{String.replace("#{status}", "_", " ")}"

  def outcome(%{outcome: :ok, method: "tools/call", task_status: status}) when status != nil,
    do: "OK, started a task"

  def outcome(%{outcome: :ok}), do: "OK"
  def outcome(%{outcome: :input_required}), do: "Asked the client a question"
  def outcome(%{outcome: :cancelled}), do: "Cancelled"
  def outcome(call), do: in_short(call)

  @doc """
  A JSON-RPC error's code, with its name if it's one of Phantom's.

      iex> Enum.map([-32602, 7], &Phantom.Dashboard.CallDetail.error_name/1)
      ["-32602 Invalid params", "7"]
  """
  def error_name(code), do: String.trim("#{code} #{@error_names[code]}")

  @doc "Where a call's trace ID is from."
  def trace_origin(:client), do: "sent by the client"
  def trace_origin(:opentelemetry), do: "from OpenTelemetry"
  def trace_origin(:generated), do: "made by Phantom, so your tracing tool doesn't know it"
  def trace_origin(_unknown), do: nil
end
