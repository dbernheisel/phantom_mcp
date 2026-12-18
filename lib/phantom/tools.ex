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
    {only, call_opts} = Keyword.pop(opts, :only, Keyword.keys(declarations))

    case List.wrap(only) -- Keyword.keys(declarations) do
      [] ->
        :ok

      unknown ->
        raise CompileError,
          file: caller.file,
          line: caller.line,
          description:
            "#{mount_name(module)} has no tools named #{inspect(unknown)}. " <>
              "It has #{inspect(Keyword.keys(declarations))}"
    end

    for name <- List.wrap(only) do
      quote do
        unquote(Keyword.fetch!(declarations, name))

        @doc false
        def unquote(name)(args, session),
          do: unquote(module).unquote(name)(args, session, unquote(call_opts))
      end
    end
  end

  defp mount_name(Phantom.Tools.Runtime), do: "mount_runtime_tools"
  defp mount_name(Phantom.Tools.Dev), do: "mount_dev_tools"
end
