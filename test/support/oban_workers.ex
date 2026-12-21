defmodule Phantom.Test.ObanWorkers do
  @moduledoc false

  defmodule Blocking do
    @moduledoc false
    use Oban.Worker, queue: :busy

    @impl Oban.Worker
    def perform(_job), do: receive(do: (:never -> :ok))
  end

  defmodule Unique do
    @moduledoc false
    use Oban.Worker,
      queue: :idle,
      unique: [period: 300, keys: [:user_id], states: [:available, :executing, :retryable]]

    @impl Oban.Worker
    def perform(_job), do: :ok
  end
end
