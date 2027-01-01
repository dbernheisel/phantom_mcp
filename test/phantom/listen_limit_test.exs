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

    state = %{session: session, timer: nil, timeout: :infinity}
    from = {self(), make_ref()}

    assert {:reply, {:error, %{code: -32025}}, ^state} =
             Session.handle_call({:subscribe_resource, "limit:///1001"}, from, state)

    # A request in the same batch as the stream's `subscriptions/listen`.
    assert {:error, %{code: -32025}} = Session.subscribe_to_resource(session, "limit:///1001")
    assert {:noreply, _} = Session.handle_cast({:subscribe_resource, "limit:///1001"}, state)
    assert Phantom.Tracker.count_listening() == 1_000
  end

  @tag :capture_log
  test "gives the web server its messages once when a notification can't be sent", %{
    session: session
  } do
    write = fn state, _id, _event, payload ->
      state = Session.release_held(state)
      JSON.encode!(payload)
      state
    end

    state = %{session: session, timer: nil, timeout: :infinity, stream_fun: write, held: [:held]}
    assert {:noreply, state} = Session.handle_cast({:send, %{text: <<255>>}}, state)
    assert_received :held
    assert {:noreply, _state} = Session.handle_cast({:send, %{text: "x"}}, state)
    refute_received :held
  end
end
