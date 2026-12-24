defmodule Phantom.DashboardTest.WebhookClient do
  @behaviour Phantom.Webhook.Client

  # Answers each attempt with the next of its statuses or errors.
  def start_link(statuses), do: Agent.start_link(fn -> statuses end, name: __MODULE__)
  def child_spec(statuses), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [statuses]}}

  @impl Phantom.Webhook.Client
  def post(_uri, _address, _headers, _body, _opts) do
    case Agent.get_and_update(__MODULE__, fn [status | rest] -> {status, rest} end) do
      200 -> {:ok, %{status: 200, body: nil}}
      status when is_integer(status) -> {:error, {:status, status}}
      reason -> {:error, reason}
    end
  end
end
