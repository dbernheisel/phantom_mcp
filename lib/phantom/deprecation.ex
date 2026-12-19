defmodule Phantom.Deprecation do
  @moduledoc false

  require Logger

  # Logged rather than `IO.warn/2`: `Phantom.Plug.init/1` can run at compile
  # time, where a compiler warning fails builds with `--warnings-as-errors`.
  # Logged once for each option and value, since Phoenix can call `init/1` on
  # every request.
  def warn_once(option, value, message) do
    key = {__MODULE__, option, value}

    if not :persistent_term.get(key, false) do
      :persistent_term.put(key, true)
      Logger.warning(message)
    end

    :ok
  end

  def pubsub(_where, nil), do: :ok

  def pubsub(where, pubsub) do
    warn_once({where, :pubsub}, pubsub, """
    `pubsub: #{inspect(pubsub)}` on #{where} is deprecated and does nothing: \
    Phantom tracks streams with Group. Remove it. Phantom 0.11 removes the \
    option.\
    """)
  end
end
