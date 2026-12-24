defmodule Phantom.DashboardTest.BrokenStore do
  # Raises, exits, returns an error, or waits for `:go` and then raises, as `:broken`
  # in the history's configuration says.
  @behaviour Phantom.Dashboard.History.Store

  @impl true
  def child_spec(_opts), do: raise("not started")

  @impl true
  def record(_name, _entry), do: break()

  @impl true
  def record_elicitation(_name, _elicitation), do: break()

  @impl true
  def resolve_elicitation(_name, _id, _resolution), do: break()

  @impl true
  def elicitations(_name), do: break()

  @impl true
  def update_task(_name, _id, _fun), do: break()

  @impl true
  def tasks(_name), do: break()

  @impl true
  def record_rejection(_name, _rejection), do: break()

  @impl true
  def rejections(_name), do: break()

  @impl true
  def list(_name, _filters), do: break()

  @impl true
  def counts(_name, _filters), do: break()

  @impl true
  def trim(_name, _keep), do: break()

  defp break do
    case Application.get_env(:phantom_mcp_dashboard, :history)[:broken] do
      :exit ->
        exit(:broken)

      :error ->
        {:error, :disk_full}

      {:wait, test} ->
        send(test, {:store_waits, self()})

        receive do
          :go -> raise "broken"
        end

      nil ->
        raise "broken"
    end
  end
end
