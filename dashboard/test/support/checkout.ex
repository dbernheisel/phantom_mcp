defmodule Phantom.DashboardTest.Checkout do
  # Functions that call each other, to trace. What they're given and return is a secret.

  def run(card), do: {quote_for(card), charge(card), :secret_receipt}
  def quote_for(card), do: {sleep(10), card}

  def charge(card) do
    {sleep(30), card}
  end

  def wait(card), do: {quote_for(card), receive(do: (:never -> :ok))}

  def countdown(0), do: :ok
  def countdown(n), do: {countdown(n - 1), n}

  defp sleep(ms), do: Process.sleep(ms)
end
