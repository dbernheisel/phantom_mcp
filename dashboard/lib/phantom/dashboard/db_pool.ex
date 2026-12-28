defmodule Phantom.Dashboard.DBPool do
  @moduledoc """
  The dashboard's DB pool page: a node's `DBConnection` pools, such as an Ecto
  repo's, each drawn as a box with its connections in it, checked out or idle,
  and the callers that wait for one outside it.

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

  # What's drawn of a larger pool or a longer queue. The numbers are always whole.
  @most_drawn 100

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
          <div class={["pool", pool.waiting > 0 && "busy"]}>
            <div>
              <div class="connections" aria-hidden="true">
                <i :for={kind <- connections(pool)} class={kind}></i>
              </div>
              <p>
                <b>{format_number(pool.in_use)} of {format_number(pool.connections)}</b> checked out
              </p>
              <p :if={unconnected(pool) > 0} class="warn">
                {format_number(unconnected(pool))} not connected
              </p>
            </div>
            <div>
              <div class="queue" aria-hidden="true">
                <i :for={_caller <- 1..drawn(pool.waiting)//1}></i>
              </div>
              <p class={if(pool.waiting > 0, do: "warn", else: "mute")}>{waiting(pool)}</p>
            </div>
          </div>
        </section>
        <p :if={pools.rows != []} class="mute">
          Each square is a connection: filled is checked out, outlined is idle, and dashed isn't
          connected. Each dot outside the box is a caller waiting for one.
        </p>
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
    do: "#{format_number(waiting)} waiting, the longest for #{format_duration(ms)}"

  defp waiting(%{waiting: 0}), do: "Nobody waiting"
  defp waiting(%{waiting: waiting}), do: "#{format_number(waiting)} waiting"

  defp drawn(count), do: min(count, @most_drawn)

  # The class of each connection's square.
  defp connections(pool) do
    [{"used", pool.in_use}, {"unconnected", unconnected(pool)}, {"idle", pool.idle}]
    |> Enum.flat_map(fn {kind, count} -> List.duplicate(kind, count) end)
    |> Enum.take(@most_drawn)
  end

  # Nil when the runtime couldn't count them.
  defp unconnected(pool), do: pool.unconnected || 0
end
