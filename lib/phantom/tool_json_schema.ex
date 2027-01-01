defmodule Phantom.Tool.JSONSchema do
  @moduledoc """
  JSON Schema for tool input and output schemas.

  Provides an Ecto-like DSL for defining input schemas that both generate
  JSON Schema for clients AND validate/coerce incoming params at dispatch time.

  ## Router usage

  When defining tools in a `Phantom.Router`, use a `do` block with `field` declarations:

      tool :search, description: "Search for stuff" do
        field :query, :string, required: true
        field :limit, :integer, default: 10
        field :tags, {:array, :string}
      end

  This generates the equivalent JSON Schema sent to clients **and** validates
  incoming arguments at dispatch time, returning structured errors for invalid
  input.

  You can still use the map-based `input_schema` option for full control:

      tool :search,
        description: "Search for stuff",
        input_schema: %{
          required: ~w[query],
          properties: %{
            query: %{type: "string", description: "Search query"},
            limit: %{type: "integer", description: "Max results"}
          }
        }

  The map-based form is advertised to clients as given, so any JSON Schema
  keyword works (`$defs`, `allOf`, `if`/`then`/`else`, ...). Server-side
  validation only checks `type`, `required`, `properties`, `enum`, and
  `items`.

  ## Type system

  | DSL type | Elixir guard | JSON Schema type |
  |----------|-------------|-----------------|
  | `:string` | `is_binary` | `"string"` |
  | `:integer` | `is_integer` | `"integer"` |
  | `:number` | `is_number` | `"number"` |
  | `:boolean` | `is_boolean` | `"boolean"` |
  | `{:array, subtype}` | `is_list` + validate each | `"array"` with `items` |
  | `:map` with `do` block | `is_map` + validate nested | `"object"` with `properties` |
  | `ModuleName` | delegate to module schema | delegate to module schema |

  ## Field options

  Every `field` accepts the following options:

  | Option | Type | Description |
  |--------|------|-------------|
  | `:required` | `boolean` | Mark the field as required (default: `false`) |
  | `:default` | `any` | Default value injected when the field is absent |
  | `:description` | `string` | Description sent to clients in the JSON Schema |
  | `:enum` or `:in` | `list` | Restrict to an allowed set of values |
  | `:exclusion` | `list` | Reject specific values |
  | `:minimum` or `:greater_than_or_equal_to` | `number` | Minimum value (inclusive) |
  | `:maximum` or `:less_than_or_equal_to` | `number` | Maximum value (inclusive) |
  | `:greater_than` | `number` | Exclusive minimum |
  | `:less_than` | `number` | Exclusive maximum |
  | `:min_length` | `integer` | Minimum string length or list length |
  | `:max_length` | `integer` | Maximum string length or list length |
  | `:length` | `integer` | Exact string length or list length |
  | `:pattern` or `:format` | `string` or `Regex` | Regex pattern the string must match |
  | `:message` | `string` | Custom error message on validation failure |
  | `:validate` | `function` | Custom validator (see below) |
  | `:redact` | `boolean` | Show `**redacted**` instead of the value in logs and errors (default: `false`, see below) |

  Options like `:in`, `:greater_than_or_equal_to`, `:less_than_or_equal_to`,
  and `:format` are Ecto-style aliases for their JSON Schema equivalents.

  ## Nested objects

  Use a `do` block on a `:map` field to define nested properties:

      tool :search, description: "Search" do
        field :query, :string, required: true

        field :filters, :map do
          field :category, :string, in: ~w[books movies music]
          field :min_price, :number, minimum: 0
        end
      end

  ## Custom validators

  The `:validate` option accepts an anonymous function, a local function name,
  or an MFA tuple. The function receives the field value and must return
  `:ok` or `{:error, reason}`:

      tool :create_user, description: "Create a user" do
        field :email, :string,
          required: true,
          pattern: ~r/@/,
          validate: fn value ->
            if String.contains?(value, "@"),
              do: :ok,
              else: {:error, "must be a valid email"}
          end

        # Or reference a local function by name:
        field :username, :string, required: true, validate: :validate_username
      end

      def validate_username(value) do
        if String.length(value) >= 3, do: :ok, else: {:error, "too short"}
      end

  ## Redacted fields

  Mark a field that holds a secret with `redact: true`. Its handler receives
  the real value, but `inspect/1`, telemetry, validation errors and crash
  reports show `**redacted**`. See the
  [Tools](tools.md#redacting-sensitive-arguments) guide.

      tool :connect_account, description: "Connect an account" do
        field :token, :string, required: true, redact: true
      end

  On a field with nested fields, it redacts all of them. Clients don't see the
  option.

  ## Reusable schemas

  Define reusable schemas as modules with `use Phantom.Tool.JSONSchema`:

      defmodule MyApp.MCP.Schemas.Filters do
        use Phantom.Tool.JSONSchema

        input_schema do
          field :category, :string
          field :min_price, :number, minimum: 0
        end
      end

  Then reference the module as a field type:

      tool :search, description: "Search" do
        field :query, :string, required: true
        field :filters, MyApp.MCP.Schemas.Filters
      end
  """

  import Phantom.Utils

  @type field :: %{
          name: atom(),
          type: atom() | {:array, atom()} | module(),
          required: boolean(),
          default: any(),
          description: String.t() | nil,
          message: String.t() | nil,
          validate:
            (any() -> :ok | {:error, String.t()}) | {module(), atom(), list()} | atom() | nil,
          enum: list() | nil,
          minimum: number() | nil,
          maximum: number() | nil,
          greater_than: number() | nil,
          less_than: number() | nil,
          min_length: non_neg_integer() | nil,
          max_length: non_neg_integer() | nil,
          length: non_neg_integer() | nil,
          pattern: String.t() | nil,
          exclusion: list() | nil,
          redact: boolean(),
          children: [field()] | nil
        }

  @type t :: %__MODULE__{
          required: [String.t()],
          type: String.t(),
          properties: map(),
          fields: [field()] | nil,
          schema: map() | nil,
          redacted: map()
        }

  @type json :: %{
          required(:type) => String.t(),
          optional(:required) => [String.t()],
          optional(:properties) => map()
        }

  @mask "**redacted**"
  @exception_fields [:__exception__, :module, :function, :arity, :protocol, :plug_status]

  # `schema` holds a map-based schema as given, so every keyword reaches clients.
  # `redacted` says where the redacted fields are, as `redact/2` reads it.
  defstruct required: [],
            type: "object",
            properties: %{},
            fields: nil,
            schema: nil,
            redacted: %{}

  @callback __input_schema__() :: t()

  defmacro __using__(_opts) do
    quote do
      @behaviour Phantom.Tool.JSONSchema
      import Phantom.Tool.JSONSchema, only: [input_schema: 1]
      @before_compile Phantom.Tool.JSONSchema
    end
  end

  defmacro __before_compile__(env) do
    input_schema = Module.get_attribute(env.module, :phantom_input_schema)

    quote do
      def __input_schema__ do
        unquote(Macro.escape(input_schema))
      end
    end
  end

  @doc """
  Define an input schema. Returns a `%JSONSchema{}` struct with validation
  metadata that is consumed by the following `tool` macro via the
  `@phantom_input_schema` attribute.

      input_schema do
        field :query, :string, required: true
        field :limit, :integer, default: 10
      end

      tool :search, description: "Search"
  """
  defmacro input_schema(do: block) do
    {defs, fields} = transform_block(block)

    quote do
      unquote_splicing(defs)

      @phantom_input_schema Phantom.Tool.JSONSchema.build_from_fields(unquote(fields))
    end
  end

  @doc false
  def transform_block({:__block__, _, exprs}) do
    {fields, defs} =
      Enum.map_reduce(exprs, [], fn expr, acc ->
        {field_ast, new_defs} = transform_field(expr)
        {field_ast, acc ++ new_defs}
      end)

    {defs, fields}
  end

  @doc false
  def transform_block(single_expr) do
    {field_ast, defs} = transform_field(single_expr)
    {defs, [field_ast]}
  end

  @doc false
  def transform_field({:field, _meta, [name, type]}) do
    ast =
      quote do
        Phantom.Tool.JSONSchema.build_field(unquote(name), unquote(type), [])
      end

    {ast, []}
  end

  @doc false
  def transform_field({:field, meta, [name, type, opts, block_opts]})
      when is_list(opts) and is_list(block_opts) do
    transform_field({:field, meta, [name, type, opts ++ block_opts]})
  end

  @doc false
  def transform_field({:field, _meta, [name, type, opts]}) when is_list(opts) do
    {block, opts} = Keyword.pop(opts, :do)
    {validate_ast, opts} = Keyword.pop(opts, :validate)

    if block do
      {nested_defs, nested_fields} = transform_block(block)

      field_ast =
        quote do
          Phantom.Tool.JSONSchema.build_field(
            unquote(name),
            :map,
            Keyword.put(unquote(opts), :children, unquote(nested_fields))
          )
        end

      {field_ast, nested_defs}
    else
      build_field_ast(name, type, opts, validate_ast)
    end
  end

  @doc false
  def build_field_ast(name, type, opts, nil) do
    ast =
      quote do
        Phantom.Tool.JSONSchema.build_field(unquote(name), unquote(type), unquote(opts))
      end

    {ast, []}
  end

  @doc false
  def build_field_ast(name, type, opts, validate_ast) do
    case classify_validator(validate_ast) do
      :anon_function ->
        {_, [{:counter, counter} | _], _} = Macro.unique_var(:v, __MODULE__)
        func_name = :"__phantom_validate_#{counter}__"

        def_ast =
          quote do
            @doc false
            def unquote(func_name)(value), do: unquote(validate_ast).(value)
          end

        field_ast =
          quote do
            Phantom.Tool.JSONSchema.build_field(
              unquote(name),
              unquote(type),
              [{:validate, {__MODULE__, unquote(func_name), []}} | unquote(opts)]
            )
          end

        {field_ast, [def_ast]}

      :local_function ->
        ast =
          quote do
            Phantom.Tool.JSONSchema.build_field(
              unquote(name),
              unquote(type),
              [{:validate, {__MODULE__, unquote(validate_ast), []}} | unquote(opts)]
            )
          end

        {ast, []}

      :passthrough ->
        ast =
          quote do
            Phantom.Tool.JSONSchema.build_field(
              unquote(name),
              unquote(type),
              [{:validate, unquote(validate_ast)} | unquote(opts)]
            )
          end

        {ast, []}
    end
  end

  @doc false
  def classify_validator({:fn, _, _}), do: :anon_function
  def classify_validator({:&, _, [{:/, _, [{{:., _, _}, _, _}, _]}]}), do: :passthrough
  def classify_validator({:&, _, _}), do: :anon_function
  def classify_validator(atom) when is_atom(atom), do: :local_function
  def classify_validator(_), do: :passthrough

  def build(nil), do: nil
  def build(%__MODULE__{} = schema), do: schema

  def build(schema) when is_map(schema) do
    %__MODULE__{
      type: schema[:type] || schema["type"] || "object",
      required: schema[:required] || schema["required"] || [],
      properties: schema[:properties] || schema["properties"] || %{},
      schema: schema
    }
  end

  @doc "Build a `%JSONSchema{}` from a list of field maps, pre-computing JSON Schema properties."
  def build_from_fields(fields) when is_list(fields) do
    {properties, required} = fields_to_json_schema(fields)

    %__MODULE__{
      type: "object",
      required: required,
      properties: properties,
      fields: fields,
      redacted: redacted_fields(fields)
    }
  end

  @doc "Build a field map from name, type, and opts."
  def build_field(name, type, opts \\ []) do
    opts = Keyword.new(opts)

    children =
      case Keyword.get(opts, :children) do
        nil -> nil
        %__MODULE__{fields: fields} -> fields
        list when is_list(list) -> list
      end

    # Ecto alias: format: ~r// or format: string → pattern:
    {format, opts} = Keyword.pop(opts, :format)

    pattern =
      case {Keyword.fetch(opts, :pattern), format} do
        {{:ok, explicit}, _} -> explicit
        {:error, %Regex{} = r} -> Regex.source(r)
        {:error, s} when is_binary(s) -> s
        {:error, nil} -> nil
      end

    # Ecto alias: in: → enum:
    {in_values, opts} = Keyword.pop(opts, :in)
    enum = Keyword.get(opts, :enum, in_values)

    # Ecto alias: greater_than_or_equal_to: → minimum:
    {gte, opts} = Keyword.pop(opts, :greater_than_or_equal_to)
    minimum = Keyword.get(opts, :minimum, gte)

    # Ecto alias: less_than_or_equal_to: → maximum:
    {lte, opts} = Keyword.pop(opts, :less_than_or_equal_to)
    maximum = Keyword.get(opts, :maximum, lte)

    %{
      name: name,
      type: type,
      required: Keyword.get(opts, :required, false),
      default: Keyword.get(opts, :default),
      description: Keyword.get(opts, :description),
      message: Keyword.get(opts, :message),
      validate: Keyword.get(opts, :validate),
      enum: enum,
      minimum: minimum,
      maximum: maximum,
      greater_than: Keyword.get(opts, :greater_than),
      less_than: Keyword.get(opts, :less_than),
      min_length: Keyword.get(opts, :min_length),
      max_length: Keyword.get(opts, :max_length),
      length: Keyword.get(opts, :length),
      pattern: pattern,
      exclusion: Keyword.get(opts, :exclusion),
      redact: redact_option!(name, Keyword.get(opts, :redact, false)),
      children: children
    }
  end

  defp redact_option!(_name, redact) when is_boolean(redact), do: redact

  defp redact_option!(name, redact) do
    raise ArgumentError,
          ":redact on field #{inspect(name)} must be a boolean, got: #{inspect(redact)}"
  end

  def to_json(nil), do: %{required: [], type: "object", properties: %{}}

  def to_json(%__MODULE__{schema: %{} = schema}) do
    if Map.has_key?(schema, :type) or Map.has_key?(schema, "type"),
      do: schema,
      else: Map.put(schema, :type, "object")
  end

  def to_json(%__MODULE__{} = schema) do
    remove_nils(%{
      required: schema.required,
      type: schema.type,
      properties: schema.properties
    })
  end

  @doc false
  def field_names(%__MODULE__{} = schema) do
    json = to_json(schema)
    for {name, _} <- json[:properties] || json["properties"] || %{}, do: to_string(name)
  end

  @doc false
  # What a redacted value is shown as.
  def mask, do: @mask

  @doc false
  # Mask the values of redacted fields, given a schema or its `redacted` map. A
  # value of the wrong shape for a field that holds redacted ones is masked
  # whole, since it may be the secret itself.
  def redact(nil, value), do: value
  def redact(%__MODULE__{redacted: redacted}, value), do: redact(redacted, value)
  def redact(redacted, value) when redacted == %{}, do: value
  def redact(:mask, _value), do: @mask

  def redact({:each, redacted}, values) when is_list(values),
    do: Enum.map(values, &redact(redacted, &1))

  def redact({:each, redacted}, value), do: redact(redacted, value)

  def redact(redacted, %{} = params) do
    Enum.reduce(redacted, params, fn {key, redacted}, params ->
      case params do
        %{^key => value} -> %{params | key => redact(redacted, value)}
        _ -> params
      end
    end)
  end

  def redact(_redacted, _value), do: @mask

  # Only the fields that hold redacted values, so masking skips the rest.
  # Clients send string keys; `Phantom.Router.call_tool/4` may nest atom keys.
  defp redacted_fields(fields) do
    for field <- fields,
        redacted = redacted_field(field),
        key <- [field.name, to_string(field.name)],
        into: %{},
        do: {key, redacted}
  end

  defp redacted_field(%{redact: true}), do: :mask

  defp redacted_field(%{children: children}) when is_list(children),
    do: children |> redacted_fields() |> presence()

  defp redacted_field(%{type: type}), do: redacted_type(type)

  defp redacted_type({:array, subtype}) do
    if redacted = redacted_type(subtype), do: {:each, redacted}
  end

  defp redacted_type(type) when type in [:string, :integer, :number, :boolean, :map, nil], do: nil

  defp redacted_type(module),
    do: if(input_schema_module?(module), do: presence(module.__input_schema__().redacted))

  defp presence(redacted) when redacted == %{}, do: nil
  defp presence(redacted), do: redacted

  @doc false
  # Raise again what failed while handling a schema's or a field's values. When
  # some are redacted, the failure can hold them in a message, a thrown value,
  # an exit reason or the arguments in the stacktrace, so only what says how and
  # where it failed is kept.
  def reraise(kind, reason, stacktrace, schema_or_field) do
    if redacts?(schema_or_field) do
      {reason, stacktrace} = redact_failure(kind, reason, stacktrace)
      :erlang.raise(kind, reason, stacktrace)
    else
      :erlang.raise(kind, reason, stacktrace)
    end
  end

  @doc false
  def redact_failure(kind, reason, stacktrace) do
    {redact_reason(kind, reason, stacktrace), Plug.Crypto.prune_args_from_stacktrace(stacktrace)}
  end

  defp redacts?(nil), do: false
  defp redacts?(%__MODULE__{redacted: redacted}), do: redacted != %{}
  defp redacts?(field), do: redacted_field(field) != nil

  defp redact_reason(:throw, _value, _stacktrace), do: @mask
  defp redact_reason(:exit, reason, _stacktrace) when is_atom(reason), do: reason
  defp redact_reason(:exit, {tag, _}, _stacktrace) when is_atom(tag), do: {tag, @mask}
  defp redact_reason(:exit, _reason, _stacktrace), do: @mask

  defp redact_reason(:error, reason, stacktrace) do
    exception = Exception.normalize(:error, reason, stacktrace)

    for {key, value} <- Map.from_struct(exception),
        key not in @exception_fields and not is_nil(value),
        reduce: exception do
      exception -> %{exception | key => @mask}
    end
  end

  @doc "Validate both DSL schemas and map-based JSON Schemas."
  def maybe_validate(nil, params), do: {:ok, params}

  def maybe_validate(%__MODULE__{fields: nil} = schema, params) do
    case validate_json(to_json(schema), params, "$") do
      [] -> {:ok, params}
      errors -> {:error, errors}
    end
  end

  def maybe_validate(%__MODULE__{fields: fields}, params) when is_list(fields),
    do: validate(fields, params)

  @doc false
  def validate_json(schema, value, path \\ "$") when is_map(schema) do
    type = schema[:type] || schema["type"]
    enum = schema[:enum] || schema["enum"]

    []
    |> json_type_error(type, value, path)
    |> json_enum_error(enum, value, path)
    |> json_object_errors(schema, value, path)
    |> json_array_errors(schema, value, path)
  end

  defp json_type_error(errors, nil, _value, _path), do: errors
  defp json_type_error(errors, "object", value, _path) when is_map(value), do: errors
  defp json_type_error(errors, "array", value, _path) when is_list(value), do: errors
  defp json_type_error(errors, "string", value, _path) when is_binary(value), do: errors
  defp json_type_error(errors, "integer", value, _path) when is_integer(value), do: errors
  defp json_type_error(errors, "number", value, _path) when is_number(value), do: errors
  defp json_type_error(errors, "boolean", value, _path) when is_boolean(value), do: errors
  defp json_type_error(errors, "null", nil, _path), do: errors

  defp json_type_error(errors, types, value, path) when is_list(types) do
    if Enum.any?(types, &(json_type_error([], &1, value, path) == [])),
      do: errors,
      else: ["#{path}: expected one of #{inspect(types)}" | errors]
  end

  defp json_type_error(errors, type, _value, path),
    do: ["#{path}: expected #{type}" | errors]

  defp json_enum_error(errors, nil, _value, _path), do: errors

  defp json_enum_error(errors, allowed, value, path) do
    if value in allowed, do: errors, else: ["#{path}: is not an allowed value" | errors]
  end

  defp json_object_errors(errors, schema, value, path) when is_map(value) do
    required = schema[:required] || schema["required"] || []
    properties = schema[:properties] || schema["properties"] || %{}

    errors =
      Enum.reduce(required, errors, fn key, acc ->
        if json_key?(value, key),
          do: acc,
          else: ["#{path}.#{key}: is required" | acc]
      end)

    Enum.reduce(properties, errors, fn {key, child_schema}, acc ->
      case fetch_json_key(value, key) do
        {:ok, child} -> validate_json(child_schema, child, "#{path}.#{key}") ++ acc
        :error -> acc
      end
    end)
  end

  defp json_object_errors(errors, _schema, _value, _path), do: errors

  defp json_array_errors(errors, schema, value, path) when is_list(value) do
    case schema[:items] || schema["items"] do
      items when is_map(items) ->
        value
        |> Enum.with_index()
        |> Enum.reduce(errors, fn {item, index}, acc ->
          validate_json(items, item, "#{path}[#{index}]") ++ acc
        end)

      _ ->
        errors
    end
  end

  defp json_array_errors(errors, _schema, _value, _path), do: errors

  defp json_key?(value, key), do: match?({:ok, _}, fetch_json_key(value, key))

  defp fetch_json_key(value, key) do
    key = to_string(key)

    case Enum.find(value, fn {candidate, _value} -> to_string(candidate) == key end) do
      {_candidate, found} -> {:ok, found}
      nil -> :error
    end
  end

  @doc """
  Validate params against the field definitions. Returns `{:ok, params_with_defaults}`
  or `{:error, [error_messages]}`.
  """
  def validate(schema_or_fields, params, handler \\ nil)

  def validate(%__MODULE__{fields: fields}, params, handler) when is_list(fields),
    do: validate(fields, params, handler)

  def validate(fields, params, _handler) when is_list(fields) and not is_map(params),
    do: {:error, ["$: expected object"]}

  def validate(fields, params, handler) when is_list(fields) do
    {params, errors} = validate_fields(fields, params, "", handler)

    case errors do
      [] -> {:ok, params}
      errors -> {:error, Enum.reverse(errors)}
    end
  end

  defp validate_fields(fields, params, prefix, handler) do
    Enum.reduce(fields, {params, []}, fn field, {params, errors} ->
      key = to_string(field.name)
      field_path = if prefix == "", do: key, else: "#{prefix}.#{key}"

      case Map.fetch(params, key) do
        {:ok, value} ->
          case validate_field(field, value, field_path, handler) do
            :ok -> {params, errors}
            {:error, new_errors} -> {params, new_errors ++ errors}
          end

        :error ->
          cond do
            field.required ->
              {params, ["Missing required field: #{field_path}" | errors]}

            field.default != nil ->
              {Map.put(params, key, field.default), errors}

            true ->
              {params, errors}
          end
      end
    end)
  end

  defp validate_field(field, value, path, handler) do
    case do_validate_field(field, value, path, handler) do
      :ok ->
        :ok

      {:error, _} when not is_nil(field.message) ->
        {:error, ["Field #{path}: #{field.message}"]}

      error ->
        error
    end
  end

  defp do_validate_field(field, value, path, handler) do
    with :ok <- check_type(field.type, field, value, path, handler) do
      []
      |> check_enum(field, value, path)
      |> check_exclusion(field.exclusion, value, path)
      |> check_minimum(field, value, path)
      |> check_maximum(field, value, path)
      |> check_greater_than(field.greater_than, value, path)
      |> check_less_than(field.less_than, value, path)
      |> check_length(field.length, value, path)
      |> check_min_length(field.min_length, value, path)
      |> check_max_length(field.max_length, value, path)
      |> check_pattern(field.pattern, value, path)
      |> check_nested(field, value, path)
      |> run_validator(field, value, path, handler)
      |> case do
        [] -> :ok
        errors -> {:error, Enum.reverse(errors)}
      end
    end
  end

  defp show(field, value) do
    case redacted_field(field) do
      :mask -> @mask
      redacted -> inspect(redact(redacted, value))
    end
  end

  defp check_type(:string, _field, value, _path, _handler) when is_binary(value), do: :ok

  defp check_type(:string, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected string, got #{show(field, value)}"]}

  defp check_type(:integer, _field, value, _path, _handler) when is_integer(value), do: :ok

  defp check_type(:integer, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected integer, got #{show(field, value)}"]}

  defp check_type(:number, _field, value, _path, _handler) when is_number(value), do: :ok

  defp check_type(:number, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected number, got #{show(field, value)}"]}

  defp check_type(:boolean, _field, value, _path, _handler) when is_boolean(value), do: :ok

  defp check_type(:boolean, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected boolean, got #{show(field, value)}"]}

  defp check_type({:array, subtype}, field, value, path, handler) when is_list(value) do
    errors =
      value
      |> Enum.with_index()
      |> Enum.reduce([], fn {elem, idx}, errors ->
        elem_path = "#{path}[#{idx}]"

        case check_type(subtype, field, elem, elem_path, handler) do
          :ok -> errors
          {:error, new_errors} -> new_errors ++ errors
        end
      end)

    case errors do
      [] -> :ok
      errors -> {:error, Enum.reverse(errors)}
    end
  end

  defp check_type({:array, _subtype}, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected array, got #{show(field, value)}"]}

  defp check_type(:map, _field, value, _path, _handler) when is_map(value), do: :ok

  defp check_type(:map, field, value, path, _handler),
    do: {:error, ["Field #{path}: expected map, got #{show(field, value)}"]}

  defp check_type(nil, _field, _value, _path, _handler), do: :ok

  defp check_type(module, field, value, path, handler) when is_atom(module) do
    if input_schema_module?(module) do
      schema = module.__input_schema__()

      do_validate_field(
        build_field(:_, nil, children: schema.fields, redact: field.redact),
        value,
        path,
        handler
      )
    else
      {:error, ["Field #{path}: unknown type #{inspect(module)}"]}
    end
  end

  defp check_enum(errors, %{enum: nil}, _value, _path), do: errors

  defp check_enum(errors, %{enum: allowed} = field, value, path) do
    if value in allowed do
      errors
    else
      [
        "Field #{path}: value #{show(field, value)} not in allowed values: #{inspect(allowed)}"
        | errors
      ]
    end
  end

  defp check_exclusion(errors, nil, _value, _path), do: errors

  defp check_exclusion(errors, excluded, value, path) do
    if value in excluded do
      ["Field #{path}: must not be one of #{inspect(excluded)}" | errors]
    else
      errors
    end
  end

  defp check_minimum(errors, %{minimum: nil}, _value, _path), do: errors

  defp check_minimum(errors, %{minimum: min} = field, value, path) when is_number(value) do
    if value >= min do
      errors
    else
      ["Field #{path}: value #{show(field, value)} is less than minimum #{min}" | errors]
    end
  end

  defp check_minimum(errors, _field, _value, _path), do: errors

  defp check_maximum(errors, %{maximum: nil}, _value, _path), do: errors

  defp check_maximum(errors, %{maximum: max} = field, value, path) when is_number(value) do
    if value <= max do
      errors
    else
      ["Field #{path}: value #{show(field, value)} is greater than maximum #{max}" | errors]
    end
  end

  defp check_maximum(errors, _field, _value, _path), do: errors

  defp check_greater_than(errors, nil, _, _), do: errors

  defp check_greater_than(errors, threshold, value, path) when is_number(value) do
    if value > threshold do
      errors
    else
      ["Field #{path}: must be greater than #{threshold}" | errors]
    end
  end

  defp check_greater_than(errors, _, _, _), do: errors

  defp check_less_than(errors, nil, _, _), do: errors

  defp check_less_than(errors, threshold, value, path) when is_number(value) do
    if value < threshold do
      errors
    else
      ["Field #{path}: must be less than #{threshold}" | errors]
    end
  end

  defp check_less_than(errors, _, _, _), do: errors

  defp check_length(errors, nil, _, _), do: errors

  defp check_length(errors, exact, value, path) when is_binary(value) do
    len = String.length(value)

    if len == exact do
      errors
    else
      ["Field #{path}: length must be exactly #{exact}, got #{len}" | errors]
    end
  end

  defp check_length(errors, exact, value, path) when is_list(value) do
    len = length(value)

    if len == exact do
      errors
    else
      ["Field #{path}: length must be exactly #{exact}, got #{len}" | errors]
    end
  end

  defp check_length(errors, _, _, _), do: errors

  defp check_min_length(errors, nil, _value, _path), do: errors

  defp check_min_length(errors, min, value, path) when is_binary(value) do
    len = String.length(value)

    if len >= min do
      errors
    else
      ["Field #{path}: string length #{len} is less than minimum #{min}" | errors]
    end
  end

  defp check_min_length(errors, min, value, path) when is_list(value) do
    len = length(value)

    if len >= min do
      errors
    else
      ["Field #{path}: length #{len} is less than minimum #{min}" | errors]
    end
  end

  defp check_min_length(errors, _min, _value, _path), do: errors

  defp check_max_length(errors, nil, _value, _path), do: errors

  defp check_max_length(errors, max, value, path) when is_binary(value) do
    len = String.length(value)

    if len <= max do
      errors
    else
      ["Field #{path}: string length #{len} is greater than maximum #{max}" | errors]
    end
  end

  defp check_max_length(errors, max, value, path) when is_list(value) do
    len = length(value)

    if len <= max do
      errors
    else
      ["Field #{path}: length #{len} is greater than maximum #{max}" | errors]
    end
  end

  defp check_max_length(errors, _max, _value, _path), do: errors

  defp check_pattern(errors, nil, _value, _path), do: errors

  defp check_pattern(errors, pattern, value, path) when is_binary(value) do
    case Regex.compile(pattern) do
      {:ok, regex} ->
        if Regex.match?(regex, value) do
          errors
        else
          ["Field #{path}: value does not match pattern #{pattern}" | errors]
        end

      _ ->
        errors
    end
  end

  defp check_pattern(errors, _pattern, _value, _path), do: errors

  defp check_nested(errors, %{children: children} = field, value, path)
       when is_list(children) and is_map(value) do
    {_params, nested_errors} =
      children |> inherit_redact(field) |> validate_fields(value, path, nil)

    nested_errors ++ errors
  end

  defp check_nested(errors, _field, _value, _path), do: errors

  defp inherit_redact(children, %{redact: true}), do: Enum.map(children, &%{&1 | redact: true})
  defp inherit_redact(children, _field), do: children

  defp run_validator(errors, field, value, path, handler) do
    case check_validate(field.validate, value, handler) do
      :ok -> errors
      {:error, reason} -> ["Field #{path}: #{show_reason(field, reason)}" | errors]
    end
  catch
    kind, reason -> reraise(kind, reason, __STACKTRACE__, field)
  end

  # A validator's reason may quote the value. The `:message` option shows a
  # fixed one instead.
  defp show_reason(field, reason), do: if(redacts?(field), do: "is invalid", else: reason)

  defp check_validate(fun, value, _handler) when is_function(fun, 1), do: fun.(value)
  defp check_validate({m, f, a}, value, _handler), do: apply(m, f, [value | a])

  defp check_validate(name, value, handler)
       when is_atom(name) and not is_nil(name) and not is_nil(handler),
       do: apply(handler, name, [value])

  defp check_validate(_validate, _value, _handler), do: :ok

  defp fields_to_json_schema(fields) do
    Enum.reduce(fields, {%{}, []}, fn field, {props, required} ->
      prop = field_to_json_property(field)
      props = Map.put(props, field.name, prop)

      required =
        if field.required do
          required ++ [to_string(field.name)]
        else
          required
        end

      {props, required}
    end)
  end

  defp field_to_json_property(field) do
    base = type_to_json(field.type, field)

    base
    |> maybe_put(:description, field.description)
    |> maybe_put(:enum, field.enum)
    |> maybe_put(:minimum, field.minimum)
    |> maybe_put(:maximum, field.maximum)
    |> maybe_put(:exclusiveMinimum, field.greater_than)
    |> maybe_put(:exclusiveMaximum, field.less_than)
    |> put_length_constraints(field)
    |> maybe_put(:pattern, field.pattern)
  end

  defp put_length_constraints(json, field) do
    case field.type do
      {:array, _} ->
        json
        |> maybe_put(:minItems, field.length || field.min_length)
        |> maybe_put(:maxItems, field.length || field.max_length)

      _ ->
        json
        |> maybe_put(:minLength, field.length || field.min_length)
        |> maybe_put(:maxLength, field.length || field.max_length)
    end
  end

  defp type_to_json(:string, _field), do: %{type: "string"}
  defp type_to_json(:integer, _field), do: %{type: "integer"}
  defp type_to_json(:number, _field), do: %{type: "number"}
  defp type_to_json(:boolean, _field), do: %{type: "boolean"}

  defp type_to_json({:array, subtype}, _field) do
    %{type: "array", items: type_to_json(subtype, nil)}
  end

  defp type_to_json(:map, %{children: children}) when is_list(children) do
    {properties, required} = fields_to_json_schema(children)
    result = %{type: "object", properties: properties}
    if required == [], do: result, else: Map.put(result, :required, required)
  end

  defp type_to_json(:map, _field), do: %{type: "object"}

  defp type_to_json(module, _field) when is_atom(module) do
    if input_schema_module?(module) do
      schema = module.__input_schema__()
      to_json(schema)
    else
      %{type: "object"}
    end
  end

  # Resolving a module-typed field needs the module loaded, which
  # `function_exported?/3` reports on but never causes. Under Mix's lazy code
  # loading a schema module named only as a field type is never loaded by
  # anything else, so asking `function_exported?/3` alone answers false for a
  # perfectly valid schema.
  #
  # `Code.ensure_compiled/1` covers both callers. Inside a `tool` declaration it
  # blocks until the module is compiled and records the compile-time dependency,
  # so a router recompiles when a schema it renders changes. At dispatch time,
  # with no compilation in flight, it loads the module like `Code.ensure_loaded/1`.
  defp input_schema_module?(module) do
    Code.ensure_compiled(module) == {:module, module} and
      function_exported?(module, :__input_schema__, 0)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
