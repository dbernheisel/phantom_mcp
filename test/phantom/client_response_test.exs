defmodule Phantom.ClientResponseTest do
  use ExUnit.Case, async: true

  # Delivery goes to the waiting process directly, so it cannot depend on the
  # request being visible in `Phantom.Tracker` yet.
  test "routes a client response to the waiting process" do
    Phantom.Tracker.subscribe_client_response("elicit-1")

    Phantom.Router.route_client_response("elicit-1", %{"action" => "accept"})
    assert_receive {:phantom_client_response, "elicit-1", %{"action" => "accept"}}

    Phantom.Router.route_client_response("elicit-1", {:error, %{"code" => -1}})
    assert_receive {:phantom_client_response, "elicit-1", {:error, %{"code" => -1}}}
  end

  test "does not deliver a response for another request" do
    Phantom.Tracker.subscribe_client_response("elicit-1")
    Phantom.Router.route_client_response("elicit-2", %{"action" => "accept"})
    refute_receive {:phantom_client_response, _, _}
  end
end
