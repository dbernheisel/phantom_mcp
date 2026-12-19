defmodule Phantom.Test.Warnings do
  @moduledoc false

  import ExUnit.Callbacks

  # `Phantom.Deprecation` warns once for each option and value, so a test
  # that asserts on a warning forgets it afterwards and warns again when the
  # test runs again in the same VM.
  def forget_on_exit(value) do
    on_exit(fn ->
      for {{Phantom.Deprecation, _option, ^value} = key, _} <- :persistent_term.get(),
          do: :persistent_term.erase(key)
    end)
  end
end
