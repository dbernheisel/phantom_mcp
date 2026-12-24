defmodule Phantom.A2A.LoadedRoutersTest.Agent do
  use Phantom.A2A.Agent, name: "Lookup", description: "Never asked"

  def handle_message(_message, ctx), do: {:reply, Phantom.A2A.Message.agent("ok"), ctx}
end

defmodule Phantom.A2A.LoadedRoutersTest.WithAgent do
  use Phantom.Router, name: "WithAgent", vsn: "1.0"

  agent "teams/:team/lookup", Phantom.A2A.LoadedRoutersTest.Agent, :resolve

  def resolve(_params, _session), do: :error
end

defmodule Phantom.A2A.LoadedRoutersTest.WithoutAgent do
  use Phantom.Router, name: "WithoutAgent", vsn: "1.0"
end

defmodule Phantom.A2A.LoadedRoutersTest do
  use ExUnit.Case, async: true

  alias Phantom.A2A.LoadedRoutersTest.WithAgent
  alias Phantom.A2A.LoadedRoutersTest.WithoutAgent

  test "the routers loaded are found without a request, with whether each has agents" do
    routers = Map.new(Phantom.Router.A2A.loaded_routers())
    assert %{WithAgent => true, WithoutAgent => false} = routers
    refute WithAgent in Phantom.Cache.routers()
    refute is_map_key(routers, Phantom.Router)
  end
end
