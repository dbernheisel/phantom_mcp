defmodule Phantom.Utils do
  @moduledoc false

  import Bitwise

  require Logger

  def remove_nils(map) do
    for {k, v} when not is_nil(v) <- map, into: %{}, do: {k, v}
  end

  @doc """
  Resolve a URL that may be a string or an MFA tuple.

  When given `{module, function, args}`, it calls `apply(module, function, args)`
  at runtime. This is useful for generating URLs from a Phoenix Endpoint or
  any other runtime URL builder.

  ## Examples

      resolve_url("https://example.com/icon.png")
      #=> "https://example.com/icon.png"

      resolve_url({MyAppWeb.Endpoint, :url, []})
      #=> "https://myapp.com"

      resolve_url({MyAppWeb.Helpers, :asset_url, ["/images/icon.png"]})
      #=> "https://myapp.com/images/icon.png"

  """
  def resolve_url({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args) do
    apply(mod, fun, args)
  rescue
    _ -> nil
  end

  def resolve_url(url) when is_binary(url), do: url
  def resolve_url(nil), do: nil

  @doc """
  Create the folder of a private file, for the application's user only, and return
  the path to open the file with.

  Call it before opening the file: until its mode is set, the file and any
  temporary files beside it are only as private as their folder. A folder that
  exists keeps its mode, and a warning is logged when other users have access.

  Call it before trapping exits, since it runs commands. On this node, callers
  that start together wait for the first to finish the folder.

  `Phantom.Dashboard.History.DETSStore`, in `phantom_mcp_dashboard`, calls it too.
  """
  def create_private_folder(path) do
    expanded = Path.expand(path)
    lock = {{__MODULE__, Path.dirname(expanded)}, self()}

    # Locks on this node only, not across the cluster: folders are per machine.
    :global.trans(lock, fn -> ensure_folder(path, expanded) end, [node()])
  end

  # Expanding `..` can lead elsewhere when the path goes through a link, so a
  # folder that exists is used as it was given.
  defp ensure_folder(path, expanded) do
    path = if path |> Path.dirname() |> File.exists?(), do: path, else: expanded

    with :ok <- ensure_folder(path), do: {:ok, path}
  end

  defp ensure_folder(path) do
    folder = Path.dirname(path)

    with {:error, :enoent} <- File.stat(folder),
         :ok <- File.mkdir_p(Path.dirname(folder)),
         :ok <- make_private_dir(folder),
         :ok <- drop_inherited_access(folder) do
      # uutils' `mkdir` (Ubuntu 26.04) can succeed when something else creates the
      # folder at the same moment, so the folder may not be the private one asked for.
      warn_when_shared(folder, path)
    else
      {:ok, _exists} -> warn_when_shared(folder, path)
      {:error, :eexist} -> warn_when_shared(folder, path)
      error -> error
    end
  end

  # `File.mkdir/1` takes no mode, and until a chmod others could enter the
  # folder. It's for when there's no shell, and says why the folder can't be
  # created.
  defp make_private_dir(folder) do
    script = ~S(PATH="${PATH:+$PATH:}/bin:/usr/bin"; umask 077 && mkdir -m 700 -- "$1")

    with :error <- run("/bin/sh", ["-c", script, "sh", folder]),
         :ok <- File.mkdir(folder),
         {:error, reason} <- File.chmod(folder, 0o700) do
      File.rmdir(folder)
      {:error, reason}
    end
  end

  # On macOS, a new folder can inherit an access control list, which applies
  # whatever its mode is. Elsewhere the mode limits it.
  defp drop_inherited_access(folder) do
    with {:unix, :darwin} <- :os.type(),
         :error <- run("/bin/chmod", ["-N", folder]) do
      File.rmdir(folder)
      {:error, :enotsup}
    else
      _private -> :ok
    end
  end

  defp run(command, args) do
    with command when is_binary(command) <- System.find_executable(command),
         {_output, 0} <- System.cmd(command, args, stderr_to_stdout: true) do
      :ok
    else
      _failed -> :error
    end
  end

  defp warn_when_shared(folder, path) do
    case File.stat(folder) do
      {:ok, %{type: :directory, mode: mode}} when (mode &&& 0o077) != 0 ->
        Logger.warning(
          "#{folder} is open to other users (mode #{Integer.to_string(mode &&& 0o777, 8)}). " <>
            "They may be able to read #{Path.basename(path)} while it's created or repaired. " <>
            "Keep it in a folder only the application's user can enter (mode 700)."
        )

      {:ok, %{type: :directory}} ->
        :ok

      {:ok, _not_a_folder} ->
        {:error, :enotdir}

      error ->
        error
    end
  end

  @doc false
  def get_var(attrs, field, keypath, env, default \\ nil) do
    case attrs[field] do
      nil ->
        if not Macro.Env.has_var?(env, {:session, nil}) do
          raise "#{inspect(field)} was not supplied to the response, and to fetch the default from the specification, Phantom requires the variable named `session` to exist."
        end

        case keypath do
          [:spec, source] ->
            quote generated: true do
              Map.get(var!(session).request.spec, unquote(source), unquote(default))
            end

          [:params | keypath] ->
            quote generated: true do
              get_in(var!(session).request.params, unquote(keypath)) || unquote(default)
            end
        end

      ast ->
        ast
    end
  end
end
