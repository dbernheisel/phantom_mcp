defmodule Phantom.Dashboard.TaskReader do
  @moduledoc false
  # Reads the tasks and the questions in each node's history for the Tasks page.
  #
  # Phantom stores no tasks, so a task's state is the one it last sent to a client. A
  # client that keeps no session can poll a task on any node, so each has only what it
  # sent itself, and they're merged here.

  import Phantom.Dashboard.Components, only: [sort_rows: 3]

  import Phantom.Dashboard.HistoryReader,
    only: [check_sorts: 2, client: 2, cut: 1, cut: 2, end_of_session: 1, given: 1, start_of_id: 1]

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Dashboard.History.TaskStates
  alias Phantom.Dashboard.HistoryReader

  # In the order the page has them, the ones that need someone first.
  @states [:stuck, :input_required, :working, :failed, :completed, :cancelled]

  @stuck_after_us 10 * 60 * 1_000_000

  @max_message_bytes 500

  @outcomes %{
    accepted: "Answered",
    declined: "Declined",
    cancelled: "Cancelled",
    error: "Client error",
    timeout: "Timed out"
  }

  @asked ~w[question name client session]
  @columns %{
    tasks: ~w[id name state started_at changed_at asked_at],
    waiting: @asked ++ ~w[waiting expires_at],
    ended: @asked ++ ~w[outcome ended_at waited]
  }

  @doc """
  The tasks of the node picked, or of `"all"`, with how many have each state, and the
  questions that wait on a client and that no longer do. Each is sorted as `sorts` says.
  """
  def read(%{"nodes" => [picked], "sorts" => sorts}, opts) do
    with :ok <- check_sorts(sorts, @columns), do: read(picked, sorts, opts)
  end

  defp read(picked, sorts, opts) do
    {answers, errors} = HistoryReader.read(picked, __MODULE__, [], opts)
    tasks = tasks(answers)

    {waiting, ended} =
      answers
      |> Enum.flat_map(fn {_node, answer} -> answer.questions end)
      |> Enum.split_with(&(&1.status == :waiting))

    {:ok,
     %{
       picked: picked,
       notes: [],
       errors: errors,
       sorts: sorts,
       tasks: sort_rows(tasks, sorts.tasks, value(sorts.tasks)),
       states: Enum.frequencies_by(tasks, & &1.state),
       waiting:
         waiting
         |> Enum.sort_by(& &1.requested_at)
         |> sort_rows(sorts.waiting, value(sorts.waiting)),
       ended:
         ended
         |> Enum.sort_by(& &1.ended_at, :desc)
         |> sort_rows(sorts.ended, value(sorts.ended)),
       histories: HistoryReader.histories(answers)
     }}
  end

  defp value({"id", _direction}), do: &given(&1.id)
  defp value({"name", _direction}), do: &given(&1.name)
  defp value({"state", _direction}), do: &rank(&1.state)
  defp value({"started_at", _direction}), do: & &1.started_at
  defp value({"changed_at", _direction}), do: & &1.changed_at
  defp value({"asked_at", _direction}), do: & &1.asked_at
  defp value({"question", _direction}), do: &given(&1.message)
  defp value({"client", _direction}), do: & &1.client
  defp value({"session", _direction}), do: &if(&1.session != :none, do: given(&1.session))
  # How long it has: the latest one asked is the shortest.
  defp value({"waiting", _direction}), do: &(-&1.requested_at)
  defp value({"expires_at", _direction}), do: & &1.expires_at
  defp value({"outcome", _direction}), do: &outcome/1
  defp value({"ended_at", _direction}), do: & &1.ended_at
  defp value({"waited", _direction}), do: &waited_us/1

  @doc "How a question that no longer waits ended, in words."
  def outcome(%{status: :lapsed}), do: "Lapsed"
  def outcome(%{outcome: outcome}), do: @outcomes[outcome] || to_string(outcome)

  @doc "How long it waited, or nil when nothing says how it ended."
  def waited_us(%{status: :lapsed}), do: nil
  def waited_us(question), do: question.ended_at - question.requested_at

  defp rank(state), do: Enum.find_index(@states, &(&1 == state))

  defp tasks(answers) do
    now = System.system_time(:microsecond)

    answers
    |> Enum.flat_map(fn {_node, answer} -> answer.tasks end)
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {_task, sent} -> sent |> merge() |> put_state(now) end)
    |> Enum.sort_by(&{rank(&1.state), -&1.changed_at})
  end

  # What each node sent of one task.
  defp merge(sent) do
    [{_sent_at, status} | _] = states = sent |> Enum.map(& &1.states) |> TaskStates.merge()

    %{
      id: hd(sent).id,
      status: status,
      name: Enum.find_value(sent, & &1.name),
      started_at: sent |> times(:started_at) |> Enum.min(fn -> nil end),
      asked_at: sent |> times(:asked_at) |> Enum.max(fn -> nil end),
      changed_at: TaskStates.since(states)
    }
  end

  defp times(sent, key), do: for(%{^key => at} when at != nil <- sent, do: at)

  defp put_state(%{status: :working, changed_at: at} = task, now)
       when now - at >= @stuck_after_us,
       do: Map.put(task, :state, :stuck)

  defp put_state(%{status: status} = task, _now), do: Map.put(task, :state, status)

  ## On each node

  @doc false
  def on_node do
    tasks = Enum.map(History.tasks(), &task/1)
    questions = Enum.map(History.elicitations(), &question/1)
    max_entries = History.max_entries()

    %{
      tasks: tasks,
      questions: questions,
      history: %{
        oldest_at: oldest_at(tasks, questions),
        full: length(tasks) >= max_entries or length(questions) >= max_entries,
        recording_since: Capture.recording_since()
      }
    }
  end

  defp oldest_at(tasks, questions) do
    tasks
    |> Enum.map(fn %{states: states} -> states |> List.last() |> elem(0) end)
    |> Enum.concat(Enum.map(questions, & &1.requested_at))
    |> Enum.min(fn -> nil end)
  end

  defp task(task) do
    %{
      # In place of the whole ID, which gives access to the task.
      key: :crypto.hash(:sha256, task.id),
      id: start_of_id(task.id),
      states: task.states,
      name: cut(task[:name]),
      started_at: task[:started_at],
      asked_at: task[:asked_at]
    }
  end

  defp question(elicitation) do
    %{
      status: elicitation.status,
      outcome: elicitation[:outcome],
      requested_at: elicitation.requested_at,
      expires_at: elicitation.expires_at,
      ended_at: elicitation[:resolved_at] || elicitation.expires_at,
      mode: elicitation[:mode],
      message: cut(elicitation[:message], @max_message_bytes),
      fields: cut(Enum.join(elicitation[:fields] || [], ", ")),
      url_host: cut(elicitation[:url_host]),
      name: cut(elicitation[:name]),
      request_id: cut(to_string(elicitation[:request_id])),
      client: client(elicitation[:client_name], elicitation[:client_version]),
      protocol: cut(elicitation[:protocol_version]),
      session: end_of_session(elicitation)
    }
  end
end
