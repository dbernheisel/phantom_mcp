defmodule Phantom.DashboardTest.OrdersRouter do
  use Phantom.Router,
    name: "Orders",
    vsn: "1.0",
    secret_key_base: "test-secret-key-base-of-sufficient-entropy-for-aes-256-gcm-encryption",
    request_state_salt: "phantom test salt"

  alias Phantom.Tool

  tool(:search_orders, description: "Finds orders")
  tool(:refund_order, description: "Refunds an order")

  @description "Summarizes an order"
  prompt(:summarize, arguments: [])

  @description "An order"
  resource("orders://list/:id", :order, mime_type: "text/plain")

  def search_orders(_params, session), do: {:reply, Tool.text("ok"), session}
  def refund_order(_params, session), do: {:reply, Tool.text("ok"), session}
  def summarize(_params, session), do: {:noreply, session}
  def order(_params, session), do: {:noreply, session}
end
