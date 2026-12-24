defmodule Phantom.Dashboard.System do
  @moduledoc """
  The dashboard's System page: every application loaded, with its version and
  whether it's started, the versions of OTP and Elixir, and the architecture.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.System} id="system" />

  It shows no environment variables until you name them. It shows their values
  as they are, so never name a secret:

      <.live_component
        module={Phantom.Dashboard.System}
        id="system"
        runtime_opts={[env_keys: ["RELEASE_NAME"]]}
      />

  `runtime_opts` takes the other options of `Phantom.Tools.Runtime` too.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :system, &Runtime.system/2)

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={system}
        id={@id}
        title="System"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@system}
      >
        <:meta :let={system}>
          <span :if={system.rows != []}>{summary(system.rows)}</span>
        </:meta>
        <section :for={row <- system.rows}>
          <h2>
            {row.node} <span :if={length(system.rows) > 1}>{applications(row)}</span>
          </h2>
          <div class="scroll">
            <table>
              <thead>
                <tr>
                  <th>Application</th>
                  <th>Version</th>
                  <th>Description</th>
                  <th>Started</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={app <- row.applications}>
                  <td><code>{app.name}</code></td>
                  <td>{app.version}</td>
                  <td class="wrap">{app.description}</td>
                  <td>{if app.started, do: "yes", else: "no"}</td>
                </tr>
              </tbody>
            </table>
          </div>
          <dl>
            <dt>Architecture</dt>
            <dd>{row.system_architecture}</dd>
            <dt>OTP / Elixir</dt>
            <dd>{row.otp_release} / {row.elixir_version}</dd>
            <dt>Environment</dt>
            <dd :if={row.env == %{}}>none named in :env_keys</dd>
            <dd :for={{name, value} <- Enum.sort(row.env)}>{variable(name, value)}</dd>
          </dl>
        </section>
      </.page>
    </div>
    """
  end

  defp summary([row]), do: applications(row)
  defp summary(rows), do: count(length(rows), "node", "nodes")

  # The list can be cut to fit. The count never is.
  defp applications(%{applications: shown, application_count: count})
       when length(shown) < count,
       do: "#{length(shown)} of #{count(count, "application", "applications")}"

  defp applications(%{application_count: count}),
    do: count(count, "application", "applications")

  defp variable(name, nil), do: "#{name} isn't set"
  defp variable(name, value), do: "#{name}=#{value}"
end
