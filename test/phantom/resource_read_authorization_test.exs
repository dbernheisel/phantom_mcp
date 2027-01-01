defmodule Phantom.ResourceReadAuthorizationTest do
  use ExUnit.Case, async: true

  defmodule Router do
    use Phantom.Router, name: "ResourceReadAuthorization", vsn: "1.0"

    resource "docs:///public/:id", :public_doc
    resource "docs:///secret/:id", :secret_doc

    def public_doc(%{"id" => id}, session),
      do: {:reply, Phantom.Resource.text("public #{id}"), session}

    def secret_doc(%{"id" => id}, session),
      do: {:reply, Phantom.Resource.text("secret #{id}"), session}
  end

  setup do
    Phantom.Test.start(router: Router)
  end

  defp session(opts \\ []), do: Phantom.Test.build_session(Router, opts)

  test "reads an allowed template" do
    session = session(allowed_resource_templates: ["public_doc"])

    assert {:ok, "docs:///public/1", %{text: "public 1"}} =
             Phantom.Test.read_resource(session, :public_doc, id: 1)
  end

  test "answers not found for another template of an allowed scheme" do
    params = %{"uri" => "docs:///secret/42"}
    session = session(allowed_resource_templates: ["public_doc"])
    request = Phantom.Test.build_request("resources/read", params: params)

    assert {:error, %{message: "Resource not found"}, _session} =
             Router.dispatch_method("resources/read", params, request, session)
  end

  test "reads every template without an allow-list" do
    assert {:ok, _uri, %{text: "secret 42"}} =
             Phantom.Test.read_resource(session(), :secret_doc, id: 42)
  end
end
