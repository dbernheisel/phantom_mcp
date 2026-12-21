# Ecto is optional, and its query macros are needed to compile this.
if Code.ensure_loaded?(Ecto.Query) do
  defmodule Phantom.Tools.Runtime.ObanQuery do
    @moduledoc false

    # The queries of `runtime_oban`, which only select. A job's `args` and
    # `meta` never are, nor counted.

    import Ecto.Query

    @compile {:no_warn_undefined, Oban.Job}

    @job_fields ~w[id state queue worker attempt max_attempts priority tags errors attempted_by
                   inserted_at scheduled_at attempted_at discarded_at]a

    def jobs(state, order, limit, filters) do
      from(j in Oban.Job,
        where: j.state == ^state,
        where: ^filters,
        order_by: ^order,
        limit: ^limit,
        select: struct(j, ^@job_fields)
      )
    end

    # Each state's jobs are cut on their own, so many of one state can't hide
    # another's.
    def workers(states, cap, filters) do
      jobs =
        states
        |> Enum.map(fn state ->
          capped =
            from(j in Oban.Job,
              where: j.state == ^state,
              where: ^filters,
              limit: ^cap,
              select: map(j, [:worker, :state, :inserted_at, :scheduled_at])
            )

          from(j in subquery(capped))
        end)
        |> Enum.reduce(&union_all(&2, ^&1))

      from(j in subquery(jobs),
        group_by: [j.worker, j.state],
        select: [j.worker, j.state, count(), max(j.inserted_at), max(j.scheduled_at)]
      )
    end

    def queues(state, filters),
      do: from(q in with_queues(state, filters), select: q.queue)

    # Each queue's jobs of a state, up to `cap`, and when its oldest was due.
    def queue_counts(state, cap, filters) do
      capped =
        from(j in Oban.Job,
          where: j.state == ^state and j.queue == parent_as(:queue).queue,
          limit: ^cap,
          select: %{id: j.id}
        )

      from(q in with_queues(state, filters),
        select: %{
          queue: q.queue,
          count: subquery(from(c in subquery(capped), select: count())),
          oldest: subquery(oldest(state))
        }
      )
    end

    # Oban's index starts with state, queue and priority, so the oldest of each
    # priority is one step in it.
    defp oldest(state) do
      by_priority =
        0..9
        |> Enum.map(fn priority ->
          from(j in Oban.Job,
            where: j.state == ^state and j.queue == parent_as(:queue).queue,
            where: j.priority == ^priority,
            select: %{at: min(j.scheduled_at)}
          )
        end)
        |> Enum.reduce(&union_all(&2, ^&1))

      from(o in subquery(by_priority), select: min(o.at))
    end

    # Finding the next queue after the last is one step in the index too,
    # however many jobs each has.
    defp with_queues(state, filters) do
      first =
        from(j in Oban.Job,
          where: j.state == ^state,
          where: ^filters,
          select: %{queue: min(j.queue)}
        )

      next =
        from(j in Oban.Job,
          where: j.state == ^state and j.queue > parent_as(:last).queue,
          where: ^filters,
          select: min(j.queue)
        )

      rest =
        from(q in "phantom_queues",
          as: :last,
          where: not is_nil(q.queue),
          select: %{queue: subquery(next)}
        )

      from(q in "phantom_queues", as: :queue, where: not is_nil(q.queue))
      |> recursive_ctes(true)
      |> with_cte("phantom_queues", as: ^union_all(first, ^rest))
    end
  end
end
