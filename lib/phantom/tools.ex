defmodule Phantom.Tools do
  @moduledoc false

  # Expands `Phantom.Router.mount_runtime_tools/1` and `mount_dev_tools/1`:
  # each tool becomes an ordinary `tool` declaration in the router, handled by
  # a function in the router that calls the built-in tool with the options.

  @doc false
  def mount(module, opts, caller) do
    unless Keyword.keyword?(opts) do
      raise CompileError,
        file: caller.file,
        line: caller.line,
        description: "#{mount_name(module)} takes a keyword list of options"
    end

    declarations = module.__tools__()
    names = Keyword.keys(declarations)
    {except, opts} = Keyword.pop(opts, :except)

    if except && Keyword.has_key?(opts, :only) do
      raise CompileError,
        file: caller.file,
        line: caller.line,
        description: "#{mount_name(module)} takes :only or :except, not both"
    end

    except = List.wrap(except)

    if invalid = Enum.find(except, &(not is_atom(&1))) do
      raise CompileError,
        file: caller.file,
        line: caller.line,
        description:
          "#{mount_name(module)} takes tool names in :except, got: #{Macro.to_string(invalid)}"
    end

    {only, call_opts} = Keyword.pop(opts, :only, names -- except)

    # Each entry is a tool name, or a name with options of its own:
    # [:runtime_memory, runtime_processes: [max_rows: 500]]
    tools =
      Enum.map(List.wrap(only), fn
        {name, tool_opts} when is_atom(name) and is_list(tool_opts) ->
          {name, Keyword.merge(call_opts, tool_opts)}

        name when is_atom(name) ->
          {name, call_opts}

        other ->
          raise CompileError,
            file: caller.file,
            line: caller.line,
            description:
              "#{mount_name(module)} takes tool names or {name, options} in :only, " <>
                "got: #{Macro.to_string(other)}"
      end)

    case (Keyword.keys(tools) ++ except) -- names do
      [] ->
        :ok

      unknown ->
        moved =
          if :runtime_eval in unknown,
            do: ". runtime_eval is now execute_code in mount_dev_tools"

        raise CompileError,
          file: caller.file,
          line: caller.line,
          description:
            "#{mount_name(module)} has no tools named #{inspect(unknown)}. " <>
              "It has #{inspect(names)}#{moved}"
    end

    for {name, tool_opts} <- tools, available?(name) do
      quote do
        unquote(Keyword.fetch!(declarations, name))

        @doc false
        def unquote(name)(args, session),
          do: unquote(module).unquote(name)(args, session, unquote(tool_opts))
      end
    end
  end

  # Checked when the router compiles. A tool named in `:only` is left out too,
  # so a router can name it whatever the application depends on.
  defp available?(:runtime_oban),
    do: Code.ensure_loaded?(Oban) and Code.ensure_loaded?(Phantom.Tools.Runtime.ObanQuery)

  defp available?(:runtime_broadway), do: Code.ensure_loaded?(Broadway)
  defp available?(:runtime_db_stats), do: Code.ensure_loaded?(Ecto.Adapters.SQL)
  defp available?(:runtime_phoenix), do: Code.ensure_loaded?(Phoenix.Endpoint)
  defp available?(_name), do: true

  defp mount_name(Phantom.Tools.Runtime), do: "mount_runtime_tools"
  defp mount_name(Phantom.Tools.Dev), do: "mount_dev_tools"
end
