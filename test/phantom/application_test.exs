defmodule Phantom.ApplicationTest do
  # Changes the application's environment, so it runs alone.
  use ExUnit.Case, async: false

  setup do
    on_exit(fn -> Application.delete_env(:phantom_mcp, :group) end)
  end

  test "Group starts with its own defaults" do
    assert Phantom.Application.group_options() == [name: Phantom.Group]
  end

  test "`config :phantom_mcp, :group` sets Group's options, but never its name", ctx do
    Application.put_env(:phantom_mcp, :group,
      name: Other,
      replicated_anti_entropy_interval: 300_000,
      replicated_peer_lease_timeout: 900_000
    )

    options = Phantom.Application.group_options()
    assert options[:name] == Phantom.Group

    start_supervised!({Group, Keyword.merge(options, name: ctx.test, log: false)})

    assert %{
             replicated_anti_entropy_interval: 300_000,
             replicated_peer_lease_timeout: 900_000
           } = Group.get_config(ctx.test)
  end
end
