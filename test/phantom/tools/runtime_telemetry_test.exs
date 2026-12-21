# Stand in for Ecto, which isn't a dependency: a running repo is found through
# `Ecto.Repo.all_running/0`, and the event it emits through its adapter's meta.
defmodule Ecto.Repo do
  def all_running, do: [Phantom.Tools.RuntimeTelemetryTest.Repo]
end

defmodule Ecto.Adapter do
  def lookup_meta(repo),
    do: %{telemetry: {repo, :debug, [:runtime_telemetry_test, :repo, :query]}}
end

defmodule Phantom.Tools.RuntimeTelemetryTest do
  use ExUnit.Case, async: true

  alias Phantom.Tools.Runtime
  alias Phantom.Tools.Runtime.TelemetryCollect
  alias Phantom.Tools.Runtime.TelemetryWindow

  @window 500
  @secret "s3cr3t-token"

  defmodule Router do
    use Phantom.Router, name: "RuntimeTelemetry", vsn: "1.0"

    mount_runtime_tools only: [:runtime_telemetry]
  end

  # LiveView's and Phoenix's own handlers get these events too, and are detached
  # for good if they fail on them, so views, sockets and metadata are real ones.
  defmodule PageLive do
    use Phoenix.LiveView, log: false

    def render(assigns), do: ~H""
  end

  import ExUnit.CaptureLog
  import Phantom.Test

  setup do
    Phantom.Test.start(router: Router)
    {:ok, session: build_session(Router)}
  end

  # Calls the tool and runs `emit` once its handlers are attached.
  defp telemetry(session, args, opts \\ [], emit) do
    args = Map.put_new(args, "window_ms", @window)

    call =
      Task.async(fn ->
        {:reply, %{structuredContent: content}, _session} =
          Runtime.runtime_telemetry(args, session, opts)

        content
      end)

    await_attached()
    emit.()
    Task.await(call, to_timeout(second: 10))
  end

  defp attached,
    do: Enum.filter(:telemetry.list_handlers([]), &match?({TelemetryWindow, _}, &1.id))

  defp await_attached, do: await(fn -> attached() != [] end)
  defp await_detached, do: await(fn -> attached() == [] end)

  defp await(fun, tries \\ 400) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the handlers never changed: #{inspect(attached())}")
      true -> Process.sleep(5) && await(fun, tries - 1)
    end
  end

  defp ms(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  defp request(route, ms, event \\ :stop, method \\ "GET") do
    metadata = %{conn: %Plug.Conn{method: method, request_path: "/#{@secret}"}, route: route}
    :telemetry.execute([:phoenix, :router_dispatch, event], %{duration: ms(ms)}, metadata)
  end

  defp job(worker, ms, event \\ :stop, queue_ms \\ 1) do
    :telemetry.execute(
      [:oban, :job, event],
      %{duration: ms(ms), queue_time: ms(queue_ms)},
      %{job: %{worker: worker, queue: "default", args: %{"token" => @secret}}}
    )
  end

  defp query(source, measurements, result \\ {:ok, %{}}) do
    measurements = Map.new(measurements, fn {key, ms} -> {key, ms(ms)} end)

    :telemetry.execute([:runtime_telemetry_test, :repo, :query], measurements, %{
      repo: __MODULE__.Repo,
      source: source,
      query: "SELECT '#{@secret}'",
      params: [@secret],
      result: result
    })
  end

  defp row(result, name), do: Enum.find(result.rows, &(&1.name == name))

  # Tests that run at the same time emit events too.
  defp rows(result, pattern), do: Enum.filter(result.rows, &(&1.name =~ pattern))

  describe "the window" do
    test "attaches handlers for the window only", %{session: session} do
      before = :telemetry.list_handlers([])
      refute Enum.any?(before, &match?({TelemetryWindow, _}, &1.id))

      telemetry(session, %{}, fn -> assert [_ | _] = attached() end)
      assert attached() == []
    end

    test "is capped by max_window_ms", %{session: session} do
      result = telemetry(session, %{"window_ms" => 60_000}, [max_window_ms: 100], fn -> :ok end)
      assert "window_ms was cut to 100." in result.notes
      assert attached() == []
    end

    test "runs one at a time on a node", %{session: session} do
      result =
        telemetry(session, %{}, fn ->
          {:reply, %{structuredContent: second}, _session} =
            Runtime.runtime_telemetry(%{"window_ms" => 1}, session)

          assert %{rows: [], notes: [note]} = second
          assert note =~ "already listening"
        end)

      refute Enum.any?(result.notes, &(&1 =~ "already listening"))
    end

    @tag :capture_log
    test "leaves no handler when the collector is killed or crashes" do
      for reason <- [:kill, :boom] do
        collector = spawn(fn -> TelemetryCollect.telemetry(collect_opts()) end)
        await_attached()
        Process.exit(collector, reason)
        await_detached()
      end
    end

    test "leaves no handler when the call times out", %{session: session} do
      {:reply, %{structuredContent: result}, _session} =
        Runtime.runtime_telemetry(%{"window_ms" => 100}, session, timeout: 0)

      assert %{rows: [], errors: [%{error: "timeout"}]} = result
      await_detached()
    end

    test "a handler whose window was killed detaches itself without a log" do
      Process.flag(:trap_exit, true)
      window = start_window()
      ref = Process.monitor(window)
      Process.exit(window, :kill)
      assert_receive {:DOWN, ^ref, :process, ^window, :killed}
      assert [_ | _] = attached()

      refute capture_log(fn -> job("After.Kill", 1) end) =~ "TelemetryWindow"
      assert attached() == []
    end
  end

  describe "sections" do
    test "times Phoenix requests by route, slowest first", %{session: session} do
      result =
        telemetry(session, %{"show" => "requests"}, fn ->
          for ms <- 1..100, do: request("/fast/:id", ms)
          request("/slow/:id", 5_000, :exception, "POST")
          request("/fast/:id", 1, :stop, "X-#{@secret}")
        end)

      assert row(result, "GET /fast/:id") == %{
               section: "requests",
               node: to_string(node()),
               name: "GET /fast/:id",
               count: 100,
               errors: 0,
               p50_us: 50_000,
               p95_us: 95_000,
               max_us: 100_000
             }

      assert %{count: 1, errors: 1, p95_us: 5_000_000} = row(result, "POST /slow/:id")
      assert %{count: 1} = row(result, "* /fast/:id")

      p95s = Enum.map(result.rows, & &1.p95_us)
      assert p95s == Enum.sort(p95s, :desc)
      refute JSON.encode!(result) =~ @secret
    end

    test "times LiveView and LiveComponent callbacks", %{session: session} do
      socket = %Phoenix.LiveView.Socket{
        view: __MODULE__.PageLive,
        assigns: %{__changed__: %{}, token: @secret}
      }

      params = %{"token" => @secret}
      metadata = %{socket: socket, params: params, session: params, uri: "/#{@secret}"}

      result =
        telemetry(session, %{"show" => "live_view"}, fn ->
          for {callback, event} <- [mount: :stop, handle_params: :stop, render: :exception] do
            :telemetry.execute(
              [:phoenix, :live_view, callback, event],
              %{duration: ms(2)},
              metadata
            )
          end

          for event <- ["save", "delete:#{@secret}", String.duplicate("a", 1_000), 7] do
            :telemetry.execute(
              [:phoenix, :live_view, :handle_event, :stop],
              %{duration: ms(3)},
              Map.put(metadata, :event, event)
            )
          end

          for {callback, event} <- [update: %{}, handle_event: %{event: "pick"}] do
            :telemetry.execute(
              [:phoenix, :live_component, callback, :stop],
              %{duration: ms(4)},
              metadata |> Map.put(:component, MyApp.Picker) |> Map.merge(event)
            )
          end
        end)

      view = inspect(__MODULE__.PageLive)

      names =
        (rows(result, view) ++ rows(result, "MyApp.Picker"))
        |> Enum.map(&{&1.name, &1.count, &1.errors})
        |> Enum.sort()

      assert names ==
               Enum.sort([
                 {"#{view} handle_event *", 2, 0},
                 {"#{view} handle_event delete:*", 1, 0},
                 {"#{view} handle_event save", 1, 0},
                 {"#{view} handle_params", 1, 0},
                 {"#{view} mount", 1, 0},
                 {"#{view} render", 1, 1},
                 {"MyApp.Picker handle_event pick", 1, 0},
                 {"MyApp.Picker update", 1, 0}
               ])

      refute JSON.encode!(result) =~ @secret
    end

    test "times channel joins and messages", %{session: session} do
      socket = %Phoenix.Socket{
        channel: MyApp.RoomChannel,
        topic: "room:#{@secret}",
        private: %{log_join: false, log_handle_in: false}
      }

      result =
        telemetry(session, %{"show" => "channels"}, fn ->
          :telemetry.execute([:phoenix, :channel_joined], %{duration: ms(1)}, %{
            socket: socket,
            params: %{"token" => @secret},
            result: :ok
          })

          for {event, ms} <- [{"new_msg", 3}, {"join", 2}] do
            :telemetry.execute([:phoenix, :channel_handled_in], %{duration: ms(ms)}, %{
              socket: socket,
              event: event,
              params: %{"body" => @secret}
            })
          end
        end)

      assert [
               %{section: "channels", name: "MyApp.RoomChannel new_msg", max_us: 3_000},
               %{section: "channels", name: "MyApp.RoomChannel join", max_us: 2_000},
               %{section: "channels", name: "MyApp.RoomChannel (join)", max_us: 1_000}
             ] = rows(result, "MyApp.RoomChannel")

      refute JSON.encode!(result) =~ @secret
    end

    test "times Ecto queries by table, with the wait for a connection", %{session: session} do
      result =
        telemetry(session, %{"show" => "ecto"}, fn ->
          query("users", total_time: 10, queue_time: 4)
          query("users", total_time: 30, queue_time: 20)
          query("users", [total_time: 1], {:error, @secret})
          query(nil, total_time: 2)
        end)

      repo = inspect(__MODULE__.Repo)

      assert [users, no_table] = result.rows
      assert %{section: "ecto", count: 3, errors: 1, max_us: 30_000} = users
      assert users.name == "#{repo} users"
      assert %{queue_p50_us: 4_000, queue_p95_us: 20_000, queue_max_us: 20_000} = users

      assert no_table.name == "#{repo} (no table)"
      assert %{queue_p50_us: nil, queue_p95_us: nil, queue_max_us: nil} = no_table
      refute JSON.encode!(result) =~ @secret
    end

    test "times Oban jobs by worker and queue", %{session: session} do
      result =
        telemetry(session, %{"show" => "oban"}, fn ->
          job("MyApp.Mailer", 10, :stop, 3)
          job("MyApp.Mailer", 20, :exception, 5)
        end)

      assert [
               %{
                 section: "oban",
                 name: "MyApp.Mailer (default)",
                 count: 2,
                 errors: 1,
                 p50_us: 10_000,
                 max_us: 20_000,
                 queue_p50_us: 3_000,
                 queue_max_us: 5_000
               }
             ] = result.rows

      refute JSON.encode!(result) =~ @secret
    end

    test "times Finch and Tesla calls by method and host", %{session: session} do
      result =
        telemetry(session, %{"show" => "http"}, fn ->
          # Finch.stream/5, which Req uses, returns its accumulator with an error.
          for {event, result} <- [
                stop: {:ok, %{}},
                stop: {:error, @secret},
                stop: {:error, @secret, []},
                exception: nil
              ] do
            :telemetry.execute([:finch, :request, event], %{duration: ms(5)}, %{
              name: MyFinch,
              request: %{method: "GET", host: "api.runtime-telemetry.test", path: "/#{@secret}"},
              result: result
            })
          end

          tesla = fn url, metadata ->
            metadata = Map.put(metadata, :env, %{method: :post, url: url})
            :telemetry.execute([:tesla, :request, :stop], %{duration: ms(1)}, metadata)
          end

          tesla.(
            "https://me:#{@secret}@hooks.runtime-telemetry.test/#{@secret}?a=#{@secret}",
            %{}
          )

          tesla.("https://hooks.runtime-telemetry.test/", %{error: :timeout})
          tesla.("/#{@secret}", %{})
          tesla.("https://me:" <> String.duplicate(@secret, 1_000), %{})
        end)

      assert %{section: "http", count: 4, errors: 3} =
               row(result, "GET api.runtime-telemetry.test")

      assert %{count: 2, errors: 1} = row(result, "POST hooks.runtime-telemetry.test")
      assert %{count: 2} = row(result, "POST *")
      assert [_, _] = rows(result, "runtime-telemetry.test")
      refute JSON.encode!(result) =~ @secret
    end

    test "shows every section by default", %{session: session} do
      result =
        telemetry(session, %{}, fn ->
          request("/runtime-telemetry-all", 9)
          job("RuntimeTelemetryAll", 8)
          query("runtime_telemetry_all", total_time: 7)
        end)

      sections =
        for row <- result.rows, row.name =~ ~r/runtime.?telemetry.?all/i, do: row.section

      assert sections == ["requests", "oban", "ecto"]
    end

    test "ignores events without the metadata it knows", %{session: session} do
      result =
        telemetry(session, %{}, fn ->
          for %{event_name: event, function: handler, config: config} <- attached() do
            handler.(event, %{}, %{}, config)
            handler.(event, %{duration: 1, total_time: 1}, %{}, config)

            handler.(
              event,
              %{duration: nil, total_time: nil},
              %{socket: nil, job: 1, env: "", conn: 1, repo: 1, source: 1},
              config
            )
          end

          job("StillListening", 1)
        end)

      assert row(result, "StillListening (default)")
    end
  end

  describe "caps" do
    test "stops at max_events, and detaches then", %{session: session} do
      opts = [max_events: 3, max_window_ms: 60_000]

      result =
        telemetry(session, %{"show" => "oban", "window_ms" => 60_000}, opts, fn ->
          for n <- 1..10, do: job("Worker", n)
          await_detached()
        end)

      assert [%{count: 3, max_us: 3_000}] = result.rows
      assert result.truncated
      assert Enum.any?(result.notes, &(&1 =~ ~r/Stopped after 3 events, \d+ ms into the window/))
    end

    test "counts names over max_names together", %{session: session} do
      result =
        telemetry(session, %{"show" => "oban"}, [max_names: 2], fn ->
          for n <- 1..5, do: job("Worker#{n}", n)
          job("Worker1", 1)
        end)

      assert [%{name: "(other)", count: 3, max_us: 5_000}, %{count: 1}, %{count: 2}] = result.rows
      assert result.truncated
      assert Enum.any?(result.notes, &(&1 =~ "More than 2 names"))
    end

    test "cuts rows to limit and says so", %{session: session} do
      result =
        telemetry(session, %{"show" => "oban", "limit" => 2}, fn ->
          for n <- 1..5, do: job("Worker#{n}", n)
        end)

      assert [%{name: "Worker5 (default)"}, %{name: "Worker4 (default)"}] = result.rows
      assert result.truncated
      assert "Showing 2 of 5 rows." in result.notes
    end
  end

  test "is called through the router", %{session: session} do
    assert %{structuredContent: %{rows: [], errors: [], truncated: false}} =
             call_tool(session, :runtime_telemetry, %{show: "oban", window_ms: 1})
  end

  defp collect_opts,
    do: %{show: nil, window_ms: 60_000, max_events: 10, max_names: 10, limit: 10}

  defp start_window do
    {:ok, pid} = TelemetryWindow.start_link([[:oban, :job, :stop]], 10)
    pid
  end
end
