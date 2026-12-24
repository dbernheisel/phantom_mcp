defmodule Phantom.DashboardTest.MCPAgent do
  use Phantom.A2A.Agent, name: "Assistant", description: "Answers"

  alias Phantom.A2A.{Message, Part}

  def handle_message(%Message{parts: [%Part{text: "explode " <> text}]}, _ctx), do: raise(text)
  def handle_message(_message, ctx), do: {:reply, Message.agent("ok"), ctx}
end
