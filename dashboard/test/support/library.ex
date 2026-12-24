defmodule Phantom.DashboardTest.Library do
  import ExUnit.Callbacks, only: [on_exit: 1]

  # As in an application that doesn't have the library, until the test ends.
  def unload(app, module) do
    ebin = app |> :code.lib_dir() |> Path.join("ebin")
    Code.delete_path(ebin)
    :code.purge(module)
    :code.delete(module)

    on_exit(fn ->
      Code.append_path(ebin)
      Code.ensure_loaded!(module)
    end)
  end
end
