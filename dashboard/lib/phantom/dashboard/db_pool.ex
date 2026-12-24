defmodule Phantom.Dashboard.DBPool do
  @moduledoc """
  The dashboard's DB pool page: a node's `DBConnection` pools, such as an Ecto
  repo's, with how many connections are checked out and who waits for one.

  Show it in a LiveView of your own with only an `id`. That LiveView decides
  who may see it:

      <.live_component module={Phantom.Dashboard.DBPool} id="db-pool" />

  Give it `runtime_opts` to read with options of `Phantom.Tools.Runtime`, such
  as `runtime_opts={[timeout: 2_000]}`.
  """
  use Phoenix.LiveComponent

  import Phantom.Dashboard.Components

  alias Phantom.Dashboard.Page
  alias Phantom.Tools.Runtime

  @doc false
  # Whether this node can show the page. Another node may differ.
  def available?, do: Code.ensure_loaded?(DBConnection)

  @doc false
  def how_to_add do
    "The DB pool page shows the connection pools of DBConnection, which Ecto uses for SQL " <>
      "databases. This application doesn't have it. Add :ecto_sql to the deps in mix.exs."
  end

  @impl true
  def update(assigns, socket), do: {:ok, Page.update(assigns, socket, &read/1)}

  @impl true
  def handle_event(event, params, socket),
    do: {:noreply, Page.handle_event(event, params, socket, &read/1)}

  defp read(socket), do: Page.read(socket, :pools, &read_pools/2)

  # The page counts the holders and waiters, so a note on how many the runtime
  # listed says nothing about it.
  defp read_pools(args, opts) do
    with {:ok, result} <- args |> Runtime.db_pool(opts) |> Page.without_count_note() do
      notes = Enum.reject(result.notes, &String.contains?(&1, "holders and waiters"))
      {:ok, %{result | notes: notes}}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.page
        :let={pools}
        id={@id}
        title="DB pool"
        nodes={@nodes}
        selected={@selected}
        picker_target={@picker_target}
        myself={@myself}
        result={@pools}
      >
        <:meta :let={pools}>
          <span :if={pools.rows != []}>{summary(pools)}</span>
        </:meta>
        <p :if={pools.rows == [] and not available?()}>{how_to_add()}</p>
        <section :for={pool <- pools.rows}>
          <h2>{name(pool)} <span :if={@selected == "all"}>{pool.node}</span></h2>
          <dl>
            <dt>Pool size</dt>
            <dd>{pool.connections}</dd>
            <dt :if={pool.unconnected not in [nil, 0]}>Not connected</dt>
            <dd :if={pool.unconnected not in [nil, 0]} class="warn">{pool.unconnected}</dd>
            <dt>Checked out</dt>
            <dd>{pool.in_use}</dd>
            <dt>Waiting for a connection</dt>
            <dd class={pool.waiting > 0 && "warn"}>{waiting(pool)}</dd>
          </dl>
        </section>
      </.page>
    </div>
    """
  end

  defp summary(%{rows: [pool], total: 1}), do: name(pool)
  defp summary(pools), do: top(pools, "pool", "pools")

  @doc false
  # A repo's pool has no name of its own, and its supervisor has the repo's.
  def name(pool), do: pool.name || pool.supervisor || pool.pool

  defp waiting(%{waiting: waiting, longest_wait_ms: ms}) when waiting > 0 and is_integer(ms),
    do: "#{format_number(waiting)}, the longest for #{format_duration(ms)}"

  defp waiting(%{waiting: waiting}), do: format_number(waiting)
end
