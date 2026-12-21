defmodule Phantom.Test.ObanWorkers.Blocking do
  @moduledoc false
  use Oban.Worker, queue: :busy

  @impl Oban.Worker
  def perform(_job), do: receive(do: (:never -> :ok))
end
