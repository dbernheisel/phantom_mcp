defmodule Phantom.Application do
  @moduledoc false
  use Application

  # Group starts first, for SessionMeta, Event.Buffer and Phantom.Tracker to
  # join, and stops last. Handoff stops first, while Group and the deliveries
  # are still running.
  @impl Application
  def start(_type, _args) do
    Supervisor.start_link(
      [
        {Group, group_options()},
        {Phantom.History, Application.get_env(:phantom_mcp, :history, [])},
        Phantom.Tracker.Relay,
        Phantom.SessionMeta,
        {Registry, keys: :unique, name: Phantom.A2A.PushRegistry},
        {Task.Supervisor, name: Phantom.A2A.PushTasks},
        {DynamicSupervisor, name: Phantom.A2A.PushSupervisor, max_children: 10_000},
        {Registry, keys: :duplicate, name: Phantom.Event.Registry},
        Phantom.Event.Buffer,
        {Task.Supervisor, name: Phantom.Event.Tasks},
        Phantom.Event.Webhook.ETSStore,
        {DynamicSupervisor, name: Phantom.Event.Supervisor},
        Phantom.Event.Webhook.Handoff
      ],
      strategy: :one_for_one,
      name: Phantom.Supervisor
    )
  end

  @doc false
  # The rest of Phantom looks Group up by this name, so configuration can't change it.
  def group_options do
    :phantom_mcp
    |> Application.get_env(:group, [])
    |> Keyword.put(:name, Phantom.Group)
  end
end
