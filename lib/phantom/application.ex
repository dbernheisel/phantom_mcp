defmodule Phantom.Application do
  @moduledoc false
  use Application

  @impl Application
  def start(_type, _args) do
    Supervisor.start_link(
      [
        Phantom.SessionMeta,
        {Registry, keys: :unique, name: Phantom.A2A.PushRegistry},
        {Task.Supervisor, name: Phantom.A2A.PushTasks},
        {DynamicSupervisor, name: Phantom.A2A.PushSupervisor, max_children: 10_000},
        {Registry, keys: :duplicate, name: Phantom.Event.Registry},
        Phantom.Event.Buffer,
        {Task.Supervisor, name: Phantom.Event.Tasks},
        Phantom.Event.Webhook.ETSStore
      ] ++ webhook_deliveries(),
      strategy: :one_for_one,
      name: Phantom.Supervisor
    )
  end

  # Handoff stops first, while Group and the deliveries are still running.
  if Code.ensure_loaded?(Group) do
    defp webhook_deliveries do
      [
        {Group, name: Phantom.Group},
        {DynamicSupervisor, name: Phantom.Event.Supervisor},
        Phantom.Event.Webhook.Handoff
      ]
    end
  else
    defp webhook_deliveries, do: [{DynamicSupervisor, name: Phantom.Event.Supervisor}]
  end
end
