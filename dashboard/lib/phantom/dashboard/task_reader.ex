defmodule Phantom.Dashboard.TaskReader do
  @moduledoc false
  # Reads the tasks and the questions in each node's history for the Tasks page.
  #
  # Phantom stores no tasks, so a task's state is the one it last sent to a client. A
  # client that keeps no session can poll a task on any node, so each has only what it
  # sent itself, and they're merged here.

  import Phantom.Dashboard.HistoryReader, only: [client: 2, cut: 1, cut: 2, end_of_session: 1]

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Dashboard.HistoryReader

  # In the order the page has them, the ones that need someone first.
  @states [:stuck, :input_required, :working, :failed, :completed, :cancelled]

  @stuck_after_us 10 * 60 * 1_000_000

  @max_message_bytes 500

  @doc """
  The tasks of the node picked, or of `"all"`, by state, with how many have each, and the
  questions that wait on a client and that no longer do.
  """
  def read(%{"nodes" => [picked]}, opts) do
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
       tasks: tasks,
       states: Enum.frequencies_by(tasks, & &1.state),
       waiting: Enum.sort_by(waiting, & &1.requested_at),
       ended: Enum.sort_by(ended, & &1.ended_at, :desc),
       histories: HistoryReader.histories(answers)
     }}
  end

  defp tasks(answers) do
    now = System.system_time(:microsecond)
    ranks = @states |> Enum.with_index() |> Map.new()

    answers
    |> Enum.flat_map(fn {_node, answer} -> answer.tasks end)
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {_task, sent} -> sent |> merge() |> put_state(now) end)
    |> Enum.sort_by(&{ranks[&1.state], -&1.changed_at})
  end

  # What each node sent of one task.
  defp merge(sent) do
    last = Enum.max_by(sent, & &1.sent_at)

    %{
      id: last.id,
      status: last.status,
      name: Enum.find_value(sent, & &1.name),
      started_at: sent |> times(:started_at) |> Enum.min(fn -> nil end),
      asked_at: sent |> times(:asked_at) |> Enum.max(fn -> nil end),
      changed_at: changed_at(last.status, sent)
    }
  end

  # A node doesn't know that another one sent a different state since.
  defp changed_at(status, sent) do
    {same, others} = Enum.split_with(sent, &(&1.status == status))
    before = times(same, :other_sent_at) ++ times(others, :sent_at)
    other_sent_at = Enum.max(before, fn -> 0 end)

    same
    |> times(:changed_at)
    |> Enum.filter(&(&1 >= other_sent_at))
    |> Enum.min(fn -> other_sent_at end)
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
    |> Enum.map(&(&1.started_at || &1.changed_at))
    |> Enum.concat(Enum.map(questions, & &1.requested_at))
    |> Enum.min(fn -> nil end)
  end

  defp task(task) do
    %{
      # In place of the whole ID, which gives access to the task.
      key: :crypto.hash(:sha256, task.id),
      id: start_of_id(task.id),
      status: task.status,
      name: cut(task[:name]),
      sent_at: task.sent_at,
      changed_at: task.changed_at,
      other_sent_at: task.other_sent_at,
      started_at: task[:started_at],
      asked_at: task[:asked_at]
    }
  end

  defp start_of_id(id) when byte_size(id) > 8, do: :binary.copy(String.byte_slice(id, 0, 8))
  defp start_of_id(_short), do: ""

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
