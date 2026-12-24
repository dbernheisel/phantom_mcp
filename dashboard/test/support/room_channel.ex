defmodule Phantom.DashboardTest.RoomChannel do
  use Phoenix.Channel

  def join("room:" <> _id, _params, socket), do: {:ok, socket}
end
