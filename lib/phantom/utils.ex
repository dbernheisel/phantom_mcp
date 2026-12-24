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
  Create the folder of a private file, for the application's user only.

  Call it before opening the file: until its mode is set, the file and any
  temporary files beside it are only as private as their folder. A folder that
  exists keeps its mode, and a warning is logged when other users have access.

  A new folder gets its mode under another name, and is then renamed, so callers
  that start together never find it open to others.

  `Phantom.Dashboard.History.DETSStore`, in `phantom_mcp_dashboard`, calls it too.
  """
  def create_private_folder(path) do
    folder = Path.dirname(path)

    case File.stat(folder) do
      {:ok, %{type: :directory, mode: mode}} -> warn_when_shared(folder, path, mode &&& 0o777)
      {:ok, _not_a_folder} -> {:error, :enotdir}
      {:error, :enoent} -> create_private_folder(folder, path)
      error -> error
    end
  end

  defp create_private_folder(folder, path) do
    new = "#{folder}.#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"

    with :ok <- File.mkdir_p(Path.dirname(folder)),
         :ok <- File.mkdir(new),
         :ok <- File.chmod(new, 0o700),
         {:error, reason} <- File.rename(new, folder) do
      File.rmdir(new)
      # Another caller's folder already has a file in it.
      if reason == :eexist, do: create_private_folder(path), else: {:error, reason}
    end
  end

  defp warn_when_shared(_folder, _path, mode) when (mode &&& 0o077) == 0, do: :ok

  defp warn_when_shared(folder, path, mode) do
    Logger.warning(
      "#{folder} is open to other users (mode #{Integer.to_string(mode, 8)}). " <>
        "They may be able to read #{Path.basename(path)} while it's created or repaired. " <>
        "Keep it in a folder only the application's user can enter (mode 700)."
    )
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
