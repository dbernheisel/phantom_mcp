defmodule Phantom.Dashboard.ReadOnlyTest do
  # The dashboard changes nothing in the node it shows.
  use ExUnit.Case, async: true

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phantom.Dashboard

  @endpoint Phantom.DashboardTest.Endpoint
  @timeout to_timeout(second: 5)

  @pages [
    Dashboard.WorthALook,
    Dashboard.Calls,
    Dashboard.Sessions,
    Dashboard.Clients,
    Dashboard.Registry,
    Dashboard.Tasks,
    Dashboard.A2A,
    Dashboard.AuthFailures,
    Dashboard.SessionTrace,
    Dashboard.Overview,
    Dashboard.System,
    Dashboard.OS,
    Dashboard.Processes,
    Dashboard.Supervisors,
    Dashboard.ETS,
    Dashboard.Ports,
    Dashboard.Errors,
    Dashboard.Telemetry,
    Dashboard.CallLatency,
    Dashboard.Metrics,
    Dashboard.Trace,
    Dashboard.Phoenix,
    Dashboard.DBPool,
    Dashboard.DBStats,
    Dashboard.Oban
  ]

  # Every event a page's markup can send. Each reads, or changes only what's shown.
  @events ~w[allocators change_target close_process find_calls open_process refresh runtime_open_page
             select_application select_node select_query show show_earlier show_kind show_later show_more sort start_trace
             toggle_call toggle_failure turn_page]

  test "no page handles an event that kills a process" do
    pid = start_supervised!({Agent, fn -> :ok end})
    params = %{"process" => inspect(pid), "pid" => inspect(pid), "node" => to_string(node())}

    for module <- [Dashboard.Live | @pages], event <- ~w[kill kill_process exit stop terminate] do
      assert_raise FunctionClauseError, fn ->
        module.handle_event(event, params, %Phoenix.LiveView.Socket{})
      end
    end

    assert Process.alive?(pid)
  end

  test "no page's markup sends any other event" do
    paths =
      ~w[worth-a-look calls sessions clients registry tasks a2a auth-failures session-trace overview system os processes supervisors ets ports errors telemetry
         call-latency metrics trace phoenix db-pool db-stats oban] ++
        ["processes?process=Phantom.Dashboard.Supervisor", "session-trace?session=18ec759d"]

    for path <- paths do
      {:ok, view, _html} = live(build_conn(), "/runtime/#{path}")
      render_async(view, @timeout)
      page = view |> render() |> LazyHTML.from_fragment()

      for attribute <- ~w[phx-click phx-change phx-submit],
          sent <- page |> LazyHTML.query("[#{attribute}]") |> LazyHTML.attribute(attribute),
          event <- events(sent),
          do: assert(event in @events)
    end
  end

  # An event's name, or the commands of a Phoenix.LiveView.JS.
  defp events("[" <> _ = commands),
    do: for(["push", %{"event" => event}] <- JSON.decode!(commands), do: event)

  defp events(name), do: [name]
end
