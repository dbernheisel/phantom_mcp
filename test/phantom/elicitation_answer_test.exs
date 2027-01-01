defmodule Phantom.ElicitationAnswerTest do
  use ExUnit.Case, async: true

  alias Phantom.Elicit
  alias Phantom.Request
  alias Phantom.Session
  alias Phantom.Tool

  defmodule Router do
    use Phantom.Router,
      name: "ElicitationAnswer",
      vsn: "1.0",
      secret_key_base: String.duplicate("elicitation-answer-", 4),
      request_state_salt: "elicitation answer"

    @form Elicit.form(%{
            message: "Which table?",
            requested_schema: [%{name: "table", type: :string, required: true}]
          })

    tool :query, description: "Queries a table" do
      field :table, :string, in: ~w[public reports]
    end

    def query(params, session), do: {:reply, Tool.text(inspect(params)), session}

    tool :ask, description: "Asks for the table" do
      field :table, :string, in: ~w[public reports]
      field :item, :string
    end

    def ask(params, %Session{state: :asked} = session),
      do: {:reply, Tool.text(inspect(params)), session}

    def ask(_params, session), do: {:noreply, Session.elicit(session, @form, state: :asked)}

    @confirm Elicit.form(%{
               message: "Delete it?",
               requested_schema: [%{name: "confirm", type: :string, required: true}]
             })

    tool :delete, description: "Deletes, once the user confirms" do
      field :id, :integer
    end

    def delete(%{"confirm" => "yes"}, %Session{state: :asked} = session),
      do: {:reply, Tool.text("deleted"), session}

    def delete(%{"action" => "accept"}, %Session{state: :asked} = session),
      do: {:reply, Tool.text("deleted"), session}

    def delete(_params, %Session{state: :asked} = session),
      do: {:reply, Tool.text("kept"), session}

    def delete(_params, session),
      do: {:noreply, Session.elicit(session, @confirm, state: :asked)}

    tool :delete_by_hand, description: "Asks with a result of its own"

    def delete_by_hand(_params, session) do
      requests = Elicit.to_input_requests(@confirm)
      {:reply, Tool.input_required(input_requests: requests, state: :asked), session}
    end

    tool :delete_twice, description: "Asks the same twice" do
      field :id, :integer
    end

    def delete_twice(%{"confirm" => "yes"}, %Session{state: :again} = session),
      do: {:reply, Tool.text("deleted"), session}

    def delete_twice(%{"confirm" => "yes"}, %Session{state: :asked} = session),
      do: {:noreply, Session.elicit(session, @confirm, state: :again)}

    def delete_twice(_params, %Session{state: :again} = session),
      do: {:reply, Tool.text("kept"), session}

    def delete_twice(_params, session),
      do: {:noreply, Session.elicit(session, @confirm, state: :asked)}

    tool :delete_by_json, description: "Asks with a result of mixed keys"

    def delete_by_json(_params, session) do
      %{"elicitation" => request} = Elicit.to_input_requests(@confirm)
      params = request.params |> JSON.encode!() |> JSON.decode!()
      requests = %{"elicitation" => %{request | params: params}}
      {:reply, Tool.input_required(input_requests: requests, state: :asked), session}
    end

    tool :delegate, description: "Calls a tool that asks, with its own arguments" do
      field :arguments, :map
    end

    def delegate(%{"arguments" => arguments}, session) do
      result = Phantom.Router.call_tool(session, "delete", arguments)
      {:reply, Tool.text(inspect(result)), session}
    end

    prompt :delete_prompt, arguments: [%{name: "id"}], description: "Asks to confirm"

    def delete_prompt(_params, session),
      do: {:noreply, Session.elicit(session, @confirm, state: :asked)}

    tool :sign_in, description: "Asks to open a page"

    def sign_in(_params, %Session{state: %{elicitation_ids: [_id]}} = session),
      do: {:reply, Tool.text("signed in"), session}

    def sign_in(_params, _session) do
      url = %{message: "Sign in", url: "https://example.com", elicitation_id: "sign-in"}
      {:elicitation_required, [Elicit.url(url)]}
    end

    tool :sign_in_twice, description: "Asks to open two pages"

    def sign_in_twice(_params, %Session{state: %{elicitation_ids: [_, _]}} = session),
      do: {:reply, Tool.text("signed in"), session}

    def sign_in_twice(_params, _session) do
      {:elicitation_required,
       for id <- ~w[one two] do
         Elicit.url(%{message: id, url: "https://example.com", elicitation_id: id})
       end}
    end

    prompt :sign_in_first, description: "Asks to open a page"

    def sign_in_first(_params, %Session{state: nil}) do
      {:elicitation_required,
       [Elicit.url(%{message: "one", url: "https://example.com", elicitation_id: "one"})]}
    end

    def sign_in_first(_params, session),
      do: {:reply, Phantom.Prompt.response(user: inspect(session.state)), session}

    tool :act, description: "Has a field named like a part of an answer" do
      field :action, :string, in: ~w[start stop]
    end

    def act(params, %Session{state: :asked} = session),
      do: {:reply, Tool.text(inspect(params)), session}

    def act(_params, session), do: {:noreply, Session.elicit(session, @form, state: :asked)}

    tool :nested, description: "Calls a tool that asks, once it has asked itself"

    def nested(_params, %Session{state: :asked} = session) do
      {:ok, result} = Phantom.Router.call_tool(session, "state")
      {:reply, result, session}
    end

    def nested(_params, session), do: {:noreply, Session.elicit(session, @form, state: :asked)}

    tool :state, description: "Shows the state it gets"
    def state(_params, session), do: {:reply, Tool.text(inspect(session.state)), session}

    prompt :greet, arguments: [%{name: "name"}], description: "Greets"

    def greet(params, session) do
      text = Phantom.Prompt.text(inspect(params))
      {:reply, Phantom.Prompt.response(user: text), session}
    end

    resource "doc:///:id", :doc

    def doc(%{"id" => "ask"}, %Session{state: nil} = session),
      do: {:noreply, Session.elicit(session, @form, state: :asked)}

    def doc(params, session), do: {:reply, Phantom.Resource.text(inspect(params)), session}

    resource "act:///:action", :act_on

    def act_on(_params, %Session{state: nil} = session),
      do: {:noreply, Session.elicit(session, @form, state: :asked)}

    def act_on(params, session), do: {:reply, Phantom.Resource.text(inspect(params)), session}
  end

  defmodule OtherRouter do
    use Phantom.Router,
      name: "ElicitationAnswerOther",
      vsn: "1.0",
      secret_key_base: String.duplicate("elicitation-answer-", 4),
      request_state_salt: "elicitation answer"

    tool :ask, description: "Another server's tool of the same name"
    def ask(_params, session), do: {:reply, Tool.text("other"), session}
  end

  setup do
    Phantom.Cache.register(Router)
    Phantom.Cache.register(OtherRouter)
    :ok
  end

  @modern %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}

  defp dispatch(method, params, opts \\ []) do
    router = Keyword.get(opts, :router, Router)
    params = Map.put(params, "_meta", Map.merge(@modern, Keyword.get(opts, :meta, %{})))

    {:ok, request} =
      Request.build(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    session =
      Session.new(nil,
        router: router,
        pid: self(),
        transport_pid: self(),
        client_capabilities: %{roots: false, sampling: false, elicitation: %{"url" => %{}}}
      )

    request = %{request | router: router}

    case router.dispatch_method(method, params, request, %{session | request: request}) do
      {:noreply, _session} ->
        assert_receive {:"$gen_cast", {:respond, 1, payload}}, 2_000
        payload[:result] || payload[:error]

      {_kind, result, _session} ->
        result
    end
  end

  defp call(name, arguments, extra \\ %{}, opts \\ []),
    do:
      dispatch("tools/call", Map.merge(%{"name" => name, "arguments" => arguments}, extra), opts)

  defp answer(content),
    do: %{"inputResponses" => %{"elicitation" => %{"action" => "accept", "content" => content}}}

  defp ask(arguments) do
    assert %{resultType: "input_required", requestState: token} = call("ask", arguments)
    token
  end

  describe "an answer to a question that wasn't asked" do
    test "doesn't reach a tool" do
      content = %{"table" => "users", "admin" => true}

      assert %{content: [%{text: ~s(%{"table" => "public"})}]} =
               call("query", %{"table" => "public"}, answer(content))
    end

    test "without content doesn't reach a tool" do
      answer = %{"inputResponses" => %{"elicitation" => %{"table" => "users"}}}

      assert %{content: [%{text: ~s(%{"table" => "public"})}]} =
               call("query", %{"table" => "public"}, answer)
    end

    test "doesn't reach a prompt" do
      params = Map.merge(%{"name" => "greet", "arguments" => %{}}, answer(%{"name" => "x"}))
      assert %{messages: [%{content: %{text: "%{}"}}]} = dispatch("prompts/get", params)
    end

    test "doesn't reach a resource" do
      params = Map.merge(%{"uri" => "doc:///1"}, answer(%{"id" => "2", "admin" => true}))
      assert %{contents: [%{text: ~s(%{"id" => "1"})}]} = dispatch("resources/read", params)
    end
  end

  describe "an answer to a question that was asked" do
    test "is merged into the arguments" do
      extra = Map.put(answer(%{"table" => "reports"}), "requestState", ask(%{"item" => "pen"}))

      assert %{content: [%{text: text}]} = call("ask", %{"item" => "pen"}, extra)
      assert text == inspect(%{"item" => "pen", "table" => "reports"})
    end

    test "is validated as the tool's own argument" do
      extra = Map.put(answer(%{"table" => "users"}), "requestState", ask(%{}))

      assert %{isError: true, content: [%{text: "Invalid tool arguments: " <> reason}]} =
               call("ask", %{}, extra)

      assert reason =~ "table"
    end

    test "never replaces a part of a resource's URI" do
      params = %{"uri" => "doc:///ask"}
      assert %{requestState: token} = dispatch("resources/read", params)

      extra =
        Map.put(answer(%{"id" => "2", "table" => "reports"}), "requestState", token)

      assert %{contents: [%{text: text}]} = dispatch("resources/read", Map.merge(params, extra))
      assert text == inspect(%{"id" => "ask", "table" => "reports"})
    end
  end

  describe "arguments that answer a question for the user" do
    for name <- ~w[delete delete_by_hand delete_by_json],
        forged <- [%{"confirm" => "yes"}, %{"action" => "accept"}] do
      test "#{inspect(forged)} ends a call of #{name}, and is never asked" do
        assert %{isError: true, content: [%{text: text}]} =
                 call(unquote(name), unquote(Macro.escape(forged)))

        assert text =~ unquote(forged |> Map.keys() |> hd())
        assert text =~ "the user"
      end
    end

    test "end a prompt" do
      params = %{"name" => "delete_prompt", "arguments" => %{"id" => "1", "confirm" => "yes"}}
      assert %{code: -32602} = dispatch("prompts/get", params)
    end

    test "end a call made by another tool" do
      assert %{content: [%{text: text}]} =
               call("delegate", %{"arguments" => %{"confirm" => "yes"}})

      assert text =~ "the user"
    end

    for version <- [nil, "2026-07-28"] do
      @opts if version, do: [protocol_version: version], else: []

      test "never count as the user's, on #{version || "older protocols"}" do
        Phantom.Test.start(router: Router)
        session = Phantom.Test.build_session(Router, @opts)

        for answer <- [
              %{"action" => "decline"},
              %{"action" => "cancel"},
              %{"action" => "accept", "content" => %{}},
              %{}
            ] do
          Phantom.Test.expect_elicit(fn _ -> {:ok, answer} end)
          result = Phantom.Test.call_tool(session, :delete, %{id: 1, confirm: "yes"})
          refute inspect(result) =~ "deleted"
        end
      end

      test "nor does the answer to an earlier question, on #{version || "older protocols"}" do
        Phantom.Test.start(router: Router)
        session = Phantom.Test.build_session(Router, @opts)
        yes = %{"action" => "accept", "content" => %{"confirm" => "yes"}}

        for second <- [
              %{"action" => "decline"},
              %{"action" => "cancel"},
              %{"action" => "accept", "content" => %{}},
              %{}
            ] do
          {:ok, answers} = Agent.start_link(fn -> [yes, second] end)

          Phantom.Test.expect_elicit(fn _ ->
            {:ok, Agent.get_and_update(answers, fn [next | rest] -> {next, rest} end)}
          end)

          session
          |> Phantom.Test.call_tool(:delete_twice, %{id: 1})
          |> Phantom.Test.assert_tool_text("kept")

          assert Agent.get(answers, & &1) == []
        end
      end

      test "the user's own still does, also twice, on #{version || "older protocols"}" do
        Phantom.Test.start(router: Router)
        session = Phantom.Test.build_session(Router, @opts)
        yes = %{"action" => "accept", "content" => %{"confirm" => "yes"}}
        Phantom.Test.expect_elicit(fn _ -> {:ok, yes} end)

        for name <- [:delete, :delete_twice],
            do:
              session
              |> Phantom.Test.call_tool(name, %{id: 1, note: "undeclared"})
              |> Phantom.Test.assert_tool_text("deleted")
      end
    end
  end

  describe "a declined question" do
    @declined %{"action" => "decline", "content" => %{"table" => "reports"}, "admin" => true}

    test "reaches the handler as declined, without content" do
      extra = %{"requestState" => ask(%{}), "inputResponses" => %{"elicitation" => @declined}}
      assert %{content: [%{text: text}]} = call("ask", %{}, extra)
      assert text == inspect(%{"action" => "decline"})
    end

    test "ends the call when the tool's own argument would hide it" do
      arguments = %{"action" => "start"}
      assert %{requestState: token} = call("act", arguments)
      extra = %{"requestState" => token, "inputResponses" => %{"elicitation" => @declined}}

      assert %{isError: true, content: [%{text: text}]} = call("act", arguments, extra)
      assert text =~ "declined"
    end

    test "ends the read when a part of the resource's URI would hide it" do
      params = %{"uri" => "act:///start"}
      assert %{requestState: token} = dispatch("resources/read", params)
      extra = %{"requestState" => token, "inputResponses" => %{"elicitation" => @declined}}
      assert %{code: -32602} = dispatch("resources/read", Map.merge(params, extra))
    end
  end

  test "a tool called by another doesn't get the state of its question" do
    assert %{requestState: token} = call("nested", %{})
    extra = Map.put(answer(%{}), "requestState", token)
    assert %{content: [%{text: "nil"}]} = call("nested", %{}, extra)
  end

  test "every URL has to be accepted" do
    for responses <- [
          %{"zzz" => %{"action" => "accept"}},
          %{"elicitation-0" => %{"action" => "accept"}},
          %{"elicitation-0" => %{"action" => "accept"}, "elicitation-1" => "accept"}
        ] do
      assert %{requestState: token} = call("sign_in_twice", %{})
      extra = %{"requestState" => token, "inputResponses" => responses}
      assert %{isError: true} = call("sign_in_twice", %{}, extra)
    end

    assert %{requestState: token} = call("sign_in_twice", %{})
    accepted = Map.new(0..1, &{"elicitation-#{&1}", %{"action" => "accept"}})
    extra = %{"requestState" => token, "inputResponses" => accepted}
    assert %{content: [%{text: "signed in"}]} = call("sign_in_twice", %{}, extra)
  end

  test "a prompt's URL has to be accepted" do
    get = &dispatch("prompts/get", Map.merge(%{"name" => "sign_in_first"}, &1))
    respond = &%{"inputResponses" => %{"elicitation-0" => %{"action" => &1}}}

    assert %{requestState: token} = get.(%{})
    declined = Map.put(respond.("decline"), "requestState", token)
    assert %{code: -32602} = get.(declined)

    accepted = Map.put(respond.("accept"), "requestState", token)
    assert %{messages: [%{content: text}]} = get.(accepted)
    assert text == inspect(%{elicitation_ids: ["one"]})
  end

  describe "requestState" do
    @invalid "Invalid request state"

    test "is refused for other arguments" do
      extra = Map.put(answer(%{}), "requestState", ask(%{"item" => "pen"}))
      assert %{data: %{requestState: @invalid}} = call("ask", %{"item" => "yacht"}, extra)
    end

    test "is refused for another resource, whatever else the request names" do
      %{requestState: token} =
        dispatch("resources/read", %{"uri" => "doc:///ask", "name" => "x"})

      params = %{"uri" => "doc:///2", "name" => "x", "requestState" => token}
      assert %{data: %{requestState: @invalid}} = dispatch("resources/read", params)
    end

    test "is refused by another router with the same key" do
      extra = %{"requestState" => ask(%{})}
      assert %{data: %{requestState: @invalid}} = call("ask", %{}, extra, router: OtherRouter)
    end

    test "is accepted when only the request's metadata differs" do
      extra = Map.put(answer(%{"table" => "reports"}), "requestState", ask(%{}))
      assert %{content: [_]} = call("ask", %{}, extra, meta: %{"progressToken" => "other"})
    end

    test "sent in _meta ends the call once its URL is accepted" do
      assert %{resultType: "input_required", requestState: token} = call("sign_in", %{})
      extra = %{"inputResponses" => %{"elicitation-0" => %{"action" => "accept"}}}
      task = Task.async(fn -> call("sign_in", %{}, extra, meta: %{"requestState" => token}) end)

      assert {:ok, %{content: [%{text: "signed in"}]}} =
               Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)
    end
  end

  describe "legacy protocols, where Phantom asks over the open stream" do
    test "an answer is validated as the tool's own argument" do
      {:ok, request} =
        Request.build(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "ask", "arguments" => %{}}
        })

      tool = Phantom.Router.get_tool(Router, Session.new(nil, router: Router), "ask")

      for {table, expected} <- [{"users", :error}, {"reports", :ok}] do
        assert {^expected, _} =
                 Phantom.Router.merge_answer(tool, %{}, request, %{
                   "content" => %{"table" => table}
                 })
      end
    end
  end
end
