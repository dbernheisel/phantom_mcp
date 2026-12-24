defmodule Phantom.DashboardTest.StubConnection do
  # A DBConnection connection that connects to nothing, or with `refuse: true`,
  # never connects.
  def connect(opts) do
    if opts[:refuse],
      do: {:error, %DBConnection.ConnectionError{message: "refused"}},
      else: {:ok, nil}
  end

  def checkout(state), do: {:ok, state}
  def ping(state), do: {:ok, state}
  def handle_status(_opts, state), do: {:idle, state}
  def disconnect(_error, _state), do: :ok
end
