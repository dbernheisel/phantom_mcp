defmodule Phantom.Tool do
  @moduledoc """
  The Model Context Protocol (MCP) allows servers to expose tools
  that can be invoked by language models. Tools enable models to
  interact with external systems, such as querying databases,
  calling APIs, or performing computations. Each tool is uniquely
  identified by a name and includes metadata describing its schema.

  https://modelcontextprotocol.io/specification/2025-03-26/server/tools

  ```mermaid
  sequenceDiagram
      participant LLM
      participant Client
      participant Server

      Note over Client,Server: Discovery
      Client->>Server: tools/list
      Server-->>Client: List of tools

      Note over Client,LLM: Tool Selection
      LLM->>Client: Select tool to use

      Note over Client,Server: Invocation
      Client->>Server: tools/call
      Server-->>Client: Tool result
      Client->>LLM: Process result

      Note over Client,Server: Updates
      Server--)Client: tools/list_changed
      Client->>Server: tools/list
      Server-->>Client: Updated tools
  ```
  """

  import Phantom.Utils

  alias Phantom.Tool.Annotation
  alias Phantom.Tool.JSONSchema

  @enforce_keys ~w[name handler function]a
  defstruct [
    :name,
    :description,
    :mime_type,
    :handler,
    :function,
    :output_schema,
    :input_schema,
    :annotations,
    :icons,
    :ui,
    meta: %{}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          handler: module(),
          function: atom(),
          mime_type: String.t(),
          meta: map(),
          input_schema: JSONSchema.t() | nil,
          output_schema: JSONSchema.t() | nil,
          annotations: Annotation.t(),
          icons: [Phantom.Icon.t()] | nil,
          ui: Phantom.UI.t() | nil
        }

  @type json :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:inputSchema) => JSONSchema.json(),
          optional(:outputSchema) => JSONSchema.json(),
          optional(:annotations) => Annotation.json()
        }

  @type image_response :: %{
          content: [%{type: :image, data: base64_binary :: binary(), mimeType: String.t()}]
        }

  @type audio_response :: %{
          content: [%{type: :audio, data: base64_binary :: binary(), mimeType: String.t()}]
        }

  @type embedded_text_resource :: %{
          required(:uri) => String.t(),
          required(:text) => String.t(),
          optional(:mimeType) => String.t(),
          optional(:title) => String.t(),
          optional(:description) => String.t()
        }
  @type embedded_blob_resource :: %{
          required(:uri) => String.t(),
          required(:data) => String.t(),
          optional(:mimeType) => String.t(),
          optional(:title) => String.t(),
          optional(:description) => String.t()
        }

  @type embedded_resource_response :: %{
          content: [
            %{
              type: :resource,
              resource: embedded_text_resource() | embedded_blob_resource()
            }
          ]
        }

  @type resource_link_response :: %{
          content: [
            %{
              type: :resource_link,
              uri: String.t(),
              name: String.t(),
              description: String.t(),
              mimeType: String.t()
            }
          ]
        }

  @type text_response :: %{
          content: [%{type: :text, text: String.t()}]
        }

  @type structured_response :: %{
          structuredContent: term(),
          content: [%{type: :text, text: json_encoded :: String.t()}]
        }

  @type error_response :: %{
          isError: true,
          content: [%{type: :text, text: String.t()}]
        }

  @type response ::
          audio_response()
          | embedded_resource_response()
          | error_response()
          | image_response()
          | resource_link_response()
          | structured_response()
          | text_response()

  @doc """
  Build a tool spec. Be intentional with the name and description when defining
  the tool since it will inform the LLM when to use the tool.

  The `Phantom.Router.tool/4` macro will build these specs.

  Fields:

  - `:name` - The name of the tool.
  - `:title` A human-readable title for the tool, useful for UI display.
  - `:description` - The description of the tool and when to use it.
  - `:mime_type` - the MIME type of the results.
  - `:handler` - The module to call.
  - `:function` - The function to call on the handler module.
  - `:output_schema` - the JSON schema of the results.
  - `:input_schema` - The JSON schema of the input arguments.
  - `:read_only` If `true`, indicates the tool does not modify its environment.
  - `:destructive` If `true`, the tool may perform destructive updates (only meaningful when `:read_only` is `false`).
  - `:idempotent` If `true`, calling the tool repeatedly with the same arguments has no additional effect (only meaningful when `:read_only` is `false`).
  - `:open_world` If `true`, the tool may interact with an "open world" of external entities.

  ## Defaults from the handler

  A handler module can describe its own tools by exporting
  `__phantom_tool__/1`. It takes the function name and returns the fields
  above as a keyword list. A field the router doesn't give is taken from it,
  so a bare declaration is enough:

      tool :runtime_memory, Phantom.Tools.Runtime

  A field the router gives wins. The router's own module can't supply
  defaults this way, because it's still being compiled when its tools are
  built.
  """
  def build(attrs) do
    attrs = attrs |> Map.new() |> put_handler_defaults()

    {annotation_attrs, attrs} =
      Map.split(attrs, ~w[title idempotent destructive read_only open_world]a)

    {ui_attrs, attrs} = Map.pop(attrs, :ui)

    attrs =
      Map.put(attrs, :name, attrs[:name] || to_string(attrs[:function]))

    validate_name!(attrs[:name])

    %{
      struct!(__MODULE__, attrs)
      | annotations: Annotation.build(annotation_attrs),
        input_schema: JSONSchema.build(attrs[:input_schema]),
        output_schema: JSONSchema.build(attrs[:output_schema]),
        icons: build_icons(attrs[:icons]),
        ui: build_ui(ui_attrs)
    }
  end

  defp put_handler_defaults(%{handler: handler, function: function} = attrs)
       when is_atom(handler) and is_atom(function) do
    if handler_defaults?(handler) do
      handler.__phantom_tool__(function)
      |> Map.new()
      |> Map.merge(attrs, fn _key, default, given ->
        if is_nil(given), do: default, else: given
      end)
    else
      attrs
    end
  end

  defp put_handler_defaults(attrs), do: attrs

  defp handler_defaults?(handler) do
    not Module.open?(handler) and match?({:module, _}, Code.ensure_compiled(handler)) and
      function_exported?(handler, :__phantom_tool__, 1)
  end

  defp build_icons(nil), do: nil
  defp build_icons(icons) when is_list(icons), do: Enum.map(icons, &Phantom.Icon.build/1)

  defp build_ui(nil), do: nil
  defp build_ui(attrs), do: Phantom.UI.build(attrs)

  @doc """
  Represent a Tool spec as json when listing the available tools to clients.
  """
  def to_json(%__MODULE__{} = tool) do
    remove_nils(%{
      name: tool.name,
      description: tool.description,
      inputSchema: JSONSchema.to_json(tool.input_schema),
      outputSchema: if(tool.output_schema, do: JSONSchema.to_json(tool.output_schema)),
      annotations: Annotation.to_json(tool.annotations),
      icons: Phantom.Icon.to_json_list(tool.icons),
      _meta: Phantom.UI.to_tool_meta(tool.ui)
    })
  end

  @spec text(map) :: structured_response()
  def text(data) when is_map(data) do
    structured(data)
  end

  @spec text(String.t()) :: text_response()
  def text(data) do
    %{content: [%{type: :text, text: data || ""}]}
  end

  @doc "Return any JSON value as structured tool content."
  @spec structured(term()) :: structured_response()
  def structured(data) do
    %{
      structuredContent: data,
      content: [%{type: :text, text: JSON.encode!(data)}]
    }
  end

  @spec error(message :: String.t()) :: error_response()
  def error(message) do
    %{content: [%{type: :text, text: message}], isError: true}
  end

  @doc """
  Tool response as audio content

  The `:mime_type` will be fetched from the current tool within the scope of
  the request if not provided, but you will need to provide the rest.

  - `binary` - Binary data.
  - `:mime_type` (optional) MIME type. Defaults to `"application/octet-stream"`

  For example:

      Phantom.Tool.audio(File.read!("game-over.wav"))

      Phantom.Tool.audio(
        File.read!("game-over.wav"),
        mime_type: "audio/wav"
      )
  """
  defmacro audio(binary, attrs \\ []) do
    mime_type =
      get_var(
        attrs,
        :mime_type,
        [:spec, :mime_type],
        __CALLER__,
        "application/octet-stream"
      )

    quote do
      %{
        content: [
          %{
            type: :audio,
            data: Base.encode64(unquote(binary)),
            mimeType: unquote(mime_type)
          }
        ]
      }
    end
  end

  @doc """
  Tool response as image content

  The `:mime_type` will be fetched from the current tool within the scope of
  the request if not provided, but you will need to provide the rest.

  - `binary` - Binary data.
  - `:mime_type` (optional) MIME type. Defaults to `"application/octet-stream"`

  For example:

      Phantom.Tool.image(File.read!("tower.png"))

      Phantom.Tool.audio(
        File.read!("tower.png"),
        mime_type: "image/png"
      )
  """
  defmacro image(binary, attrs \\ []) do
    mime_type =
      get_var(
        attrs,
        :mime_type,
        [:spec, :mime_type],
        __CALLER__,
        "application/octet-stream"
      )

    quote do
      %{
        content: [
          %{
            type: :image,
            data: Base.encode64(unquote(binary)),
            mimeType: unquote(mime_type)
          }
        ]
      }
    end
  end

  @doc """
  Embedded resource response.

  Typically used with your router's `read_resource/3` function.
  See `Phantom.Router.read_resource/3` for more information
  """
  @spec embedded_resource(string_uri :: String.t(), map()) :: embedded_resource_response()
  def embedded_resource(uri, resource) do
    %{
      content: [%{type: :resource, resource: Map.put(resource, :uri, uri)}]
    }
  end

  @doc """
  Resource link reponse.

  Typically used with your router's `resource_uri/3` function.
  See `Phantom.Router.resource_uri/3` for more information.
  """
  @spec resource_link(string_uri :: String.t(), Phantom.ResourceTemplate.t(), map()) ::
          resource_link_response()
  def resource_link(uri, resource_template, resource_attrs \\ %{}) do
    resource_attrs = Map.new(resource_attrs)
    resource_link = Phantom.Resource.resource_link(uri, resource_template, resource_attrs)

    %{
      content: [
        remove_nils(Map.put(resource_link, :type, :resource_link))
      ]
    }
  end

  @doc """
  Tool response indicating the server needs more input from the client before
  it can complete this call (MCP `2026-07-28` stateless-core flow).

  Returns a result map with the raw `requestState` term. The Plug dispatcher
  encrypts that term with `Phantom.RequestState` before it leaves the server;
  the client echoes the resulting opaque token back in `_meta.requestState`
  on the follow-up `tools/call`, and Phantom restores it onto
  `session.state` so the handler can resume.

  At least one of these options is required:

  - `:input_requests` — non-empty map of stable request keys to embedded MCP requests
  - `:state` — any term the handler needs to resume work; arrives at
    `session.state` on the follow-up call

  See the [Elicitation](elicitation.md#re-entry) guide for the full multi-round-trip pattern.
  """
  def input_required(opts) do
    input_requests = Keyword.get(opts, :input_requests)
    state? = Keyword.has_key?(opts, :state)

    if not is_nil(input_requests) and
         not (is_map(input_requests) and map_size(input_requests) > 0) do
      raise ArgumentError, ":input_requests must be a non-empty map"
    end

    unless state? or is_map(input_requests) do
      raise ArgumentError, ":state or :input_requests is required"
    end

    result = maybe_put(%{resultType: "input_required"}, :inputRequests, input_requests)

    if state?,
      do: Map.put(result, :requestState, Keyword.fetch!(opts, :state)),
      else: result
  end

  @doc """
  Build an `input_required` result from an `Elicit` struct and an opaque
  `requestState` term.

  The `request_state` is passed through verbatim; the dispatcher encrypts
  it with `Phantom.RequestState` before the response leaves the server.
  """
  @spec input_required(Phantom.Elicit.t(), term()) :: map()
  def input_required(%Phantom.Elicit{} = elicit, request_state) do
    %{
      resultType: "input_required",
      inputRequests: Phantom.Elicit.to_input_requests(elicit),
      requestState: request_state
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc "Formats the response from an MCP Router to the MCP specification"
  def response(%{resultType: result_type} = results)
      when result_type in ["input_required", "inputRequired"],
      do: results

  def response(%{content: _} = results), do: results

  def response(results) do
    %{content: List.wrap(results)}
  end

  defp validate_name!("") do
    raise ArgumentError, "tool name must be between 1 and 128 characters, got: empty string"
  end

  defp validate_name!(name) when byte_size(name) > 128 do
    raise ArgumentError, "tool name must be between 1 and 128 characters, got: #{inspect(name)}"
  end

  defp validate_name!(name) when is_atom(name), do: validate_name!(to_string(name))

  defp validate_name!(name) do
    unless name =~ ~r/^[A-Za-z0-9_\-.]+$/ do
      raise ArgumentError,
            "tool name must only contain letters, digits, underscores, dashes, and dots, got: #{inspect(name)}"
    end
  end
end
