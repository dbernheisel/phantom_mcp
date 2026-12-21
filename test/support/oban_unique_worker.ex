defmodule Phantom.Test.ObanWorkers.Unique do
  @moduledoc false
  use Oban.Worker,
    queue: :idle,
    unique: [period: 300, keys: [:user_id], states: [:available, :executing, :retryable]]

  @impl Oban.Worker
  def perform(_job), do: :ok
end
