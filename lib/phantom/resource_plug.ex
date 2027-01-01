defmodule Phantom.ResourcePlug do
  @moduledoc false

  @behaviour Plug
  import Plug.Conn

  alias Phantom.Request
  alias Phantom.Resource
  alias Phantom.Session

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{assigns: %{resolve_resource: true}} = fake_conn, _opts) do
    assign(
      fake_conn,
      :result,
      {:resolved_resource, fake_conn.path_params, fake_conn.assigns.resource_template}
    )
  end

  def call(%{assigns: %{resource_template: %{scheme: "skill"} = template}} = fake_conn, _opts) do
    %{session: session, uri: uri} = fake_conn.assigns
    session = %{session | request: %{session.request | spec: template}}
    result = Phantom.Router.Skills.read(template, fake_conn.path_params, uri, session)
    assign(fake_conn, :result, wrap(result, uri, session))
  end

  # A scheme's router matches every template of the scheme, so check the one it matched.
  def call(%{assigns: %{resource_template: template, session: session}} = fake_conn, opts) do
    if allowed?(template, session),
      do: read(fake_conn),
      else: __MODULE__.NotFound.call(fake_conn, opts)
  end

  defp allowed?(_template, %{allowed_resource_templates: nil}), do: true
  defp allowed?(template, session), do: template.name in session.allowed_resource_templates

  defp read(fake_conn) do
    session = %{
      fake_conn.assigns.session
      | request: %{fake_conn.assigns.session.request | spec: fake_conn.assigns.resource_template}
    }

    handler = fake_conn.assigns.resource_template.handler
    function = fake_conn.assigns.resource_template.function

    # An answer never replaces what the URI says.
    path_params =
      session.request |> Phantom.Router.input_response_args() |> Map.merge(fake_conn.path_params)

    args =
      if function_exported?(handler, function, 3) do
        [path_params, session, fake_conn]
      else
        [path_params, session]
      end

    # Like `Phantom.Router.merge_answer/4`, the URI mustn't hide a refusal.
    hides_refusal? =
      is_map_key(fake_conn.path_params, "action") and
        Phantom.Router.refused_input?(session.request)

    result =
      try do
        if hides_refusal?,
          do: {:error, Request.invalid_params(%{elicit: "The question was declined"})},
          else: apply(handler, function, args)
      rescue
        _e in FunctionClauseError ->
          {:error,
           Phantom.Request.resource_not_found(
             %{uri: fake_conn.assigns.uri},
             fake_conn.assigns.session
           ), fake_conn.assigns.session}
      end

    assign(
      fake_conn,
      :result,
      wrap(result, fake_conn.assigns.uri, fake_conn.assigns.session)
    )
  end

  defp wrap({:error, reason}, _uri, session) do
    {:error, reason, session}
  end

  defp wrap({:error, _reason, %Session{}} = result, _uri, _session), do: result

  defp wrap(nil, uri, session) do
    {:error, Request.resource_not_found(%{uri: uri}, session), session}
  end

  defp wrap(
         {:noreply, %Session{pending_elicit: {elicit, state}} = session},
         _uri,
         _original_session
       ) do
    if Session.stateless?(session) and Session.elicitation_supported?(session, elicit) do
      result =
        elicit
        |> Phantom.Tool.input_required(state)
        |> Phantom.Router.encode_request_state(session)

      {:reply, result, %{session | pending_elicit: nil}}
    else
      {:error, Request.missing_capability(["elicitation"]), session}
    end
  end

  defp wrap({:noreply, %Session{}} = result, _uri, _session), do: result

  defp wrap({:reply, %{resultType: type} = result, %Session{} = session}, _uri, _session)
       when type in ["input_required", "inputRequired"],
       do: {:reply, Phantom.Router.encode_request_state(result, session), session}

  defp wrap({:reply, nil, %Session{} = session}, uri, _session) do
    {:error, Request.resource_not_found(%{uri: uri}, session), session}
  end

  defp wrap({:reply, %{code: code, message: _} = error, %Session{} = session}, _uri, _session)
       when is_integer(code) and code < 0 do
    {:error, error, session}
  end

  defp wrap({:reply, results, %Session{} = session}, _uri, _session) do
    {:reply, Resource.response(results), session}
  end

  defmodule NotFound do
    @moduledoc false

    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      session = conn.assigns.session
      result = Phantom.Request.resource_not_found(%{uri: conn.assigns.uri}, session)
      assign(conn, :result, {:error, result, session})
    end
  end
end
