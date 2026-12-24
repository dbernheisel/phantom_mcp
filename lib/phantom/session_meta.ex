defmodule Phantom.SessionMeta do
  @moduledoc false
  # What a client declares in `initialize` (its capabilities and info), for
  # the protocol versions with sessions. Every node keeps a copy, so a request
  # on any node finds it, no matter which streams are open. Each node's server
  # joins one Group process group, and writes reach the others through
  # `Group.dispatch/3`.

  use GenServer

  @table __MODULE__
  @ttl :timer.hours(24)
  @sweep_interval :timer.minutes(1)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Store metadata for a session on every node. Expires after `:ttl` ms without reads."
  def put(session_id, meta, opts \\ []) do
    ttl = Keyword.get(opts, :ttl, @ttl)
    insert(session_id, meta, ttl)
    dispatch({:put, session_id, meta, ttl})
  end

  @doc "Read a session's metadata on this node, or `nil`."
  def get(session_id) do
    now = now()

    with true <- table?(),
         [{^session_id, meta, expires_at}] when expires_at > now <-
           :ets.lookup(@table, session_id) do
      :ets.update_element(@table, session_id, {3, now + @ttl})
      meta
    else
      _ -> nil
    end
  end

  @doc "Every session on this node, with its metadata. Unlike `get/1`, it doesn't keep them longer."
  def list do
    if table?(),
      do:
        :ets.select(@table, [
          {{:"$1", :"$2", :"$3"}, [{:>, :"$3", now()}], [{{:"$1", :"$2"}}]}
        ]),
      else: []
  end

  @doc "Whether session metadata is kept on this node."
  def available?, do: table?()

  @doc "Remove a session's metadata from every node."
  def delete(session_id) do
    if table?(), do: :ets.delete(@table, session_id)
    dispatch({:delete, session_id})
  end

  @impl GenServer
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_interval)
    {:ok, nil, {:continue, :join}}
  end

  @impl GenServer
  def handle_continue(:join, state) do
    join()
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({__MODULE__, origin, message}, state) do
    if origin != node(), do: apply_message(message)
    {:noreply, state}
  end

  # Group's memberships end with the process that owns them; join the next.
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state),
    do: {:noreply, state, {:continue, :join}}

  def handle_info(:join, state), do: {:noreply, state, {:continue, :join}}

  def handle_info(:sweep, state) do
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now()}], [true]}])
    Process.send_after(self(), :sweep, @sweep_interval)
    {:noreply, state}
  end

  defp apply_message({:put, session_id, meta, ttl}), do: insert(session_id, meta, ttl)
  defp apply_message({:delete, session_id}), do: :ets.delete(@table, session_id)

  defp insert(session_id, meta, ttl) do
    if table?(), do: :ets.insert(@table, {session_id, meta, now() + ttl})
    :ok
  end

  # The table is absent when the application is not started, as in an escript.
  defp table?, do: :ets.whereis(@table) != :undefined

  defp now, do: System.monotonic_time(:millisecond)

  @group Phantom.Group
  @members "phantom/session-meta"
  @rejoin_interval :timer.seconds(1)

  defp join do
    with {:ok, _pid, _ref} <- Group.monitor_generation(@group),
         :ok <- Group.join(@group, @members) do
      :ok
    else
      _ -> retry_join()
    end
  catch
    :exit, _reason -> retry_join()
  end

  defp retry_join, do: Process.send_after(self(), :join, @rejoin_interval)

  defp dispatch(message) do
    if table?(), do: Group.dispatch(@group, @members, {__MODULE__, node(), message})
    :ok
  end
end
