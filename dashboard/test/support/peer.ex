defmodule Phantom.DashboardTest.Peer do
  # Another node with this one's code, connected to it.
  def start(name) do
    {:ok, peer, node} =
      :peer.start(%{
        name: name,
        host: ~c"127.0.0.1",
        args: [~c"-setcookie", Atom.to_charlist(Node.get_cookie())]
      })

    :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
    {peer, node}
  end
end
