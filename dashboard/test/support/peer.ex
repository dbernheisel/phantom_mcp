defmodule Phantom.DashboardTest.Peer do
  # Another node with this one's code, connected to it.
  def start(name) do
    {peer, node} = start_bare(name)
    :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
    {peer, node}
  end

  # Another node with Erlang alone, as one that doesn't run phantom_mcp.
  def start_bare(name) do
    {:ok, peer, node} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    {peer, node}
  end

  # Another node that stays connected and never answers.
  def start_stuck(name) do
    {_peer, node} = start(name)
    {stick(node), node}
  end

  # Leaves a node connected, but it never answers again.
  def stick(node) do
    os_pid = :erpc.call(node, System, :pid, [])
    {_, 0} = System.cmd("kill", ["-STOP", os_pid])
    os_pid
  end

  def stop(peer, node) do
    :ok = :peer.stop(peer)
    wait_until_gone(node)
  end

  def kill(os_pid, node) do
    {_, 0} = System.cmd("kill", ["-KILL", os_pid])
    wait_until_gone(node)
  end

  # Until then, the next test's pages list it too.
  defp wait_until_gone(node) do
    Node.monitor(node, true)

    receive do
      {:nodedown, ^node} -> :ok
    after
      5_000 -> raise "#{node} is still connected"
    end
  end
end
