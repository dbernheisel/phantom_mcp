defmodule Phantom.ListenLimitTest do
  use ExUnit.Case, async: true

  alias Phantom.Session

  defmodule Router do
    use Phantom.Router, name: "ListenLimit", vsn: "1.0"

    resource "limit:///:id", :item
    def item(_params, session), do: {:reply, Phantom.Resource.text("item"), session}
  end

  setup do
    Phantom.Cache.register(Router)
    on_exit(fn -> Phantom.Tracker.untrack(self()) end)
    %{session: Session.new(nil, router: Router, pid: self(), transport_pid: self())}
  end

  defp filter(range), do: %{"resourceSubscriptions" => Enum.map(range, &"limit:///#{&1}")}

  test "counts what the stream already listens to", %{session: session} do
    session = %{session | tracked: true}
    assert {:ok, session} = Session.listen(session, 1, filter(1..600))

    assert {:error, %{code: -32025, data: %{limit: 1_000, requested: 1_200}}} =
             Session.listen(session, 2, filter(601..1_200))

    assert {:ok, _session} = Session.listen(session, 3, filter(601..1_000))
  end
end
