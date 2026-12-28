defmodule Phantom.Dashboard.HistoryReader do
  @moduledoc false
  # What the readers of the pages on the history do the same: ask each node, and read
  # its history there.

  alias Phantom.Dashboard.History
  alias Phantom.Dashboard.History.Capture
  alias Phantom.Request

  @timeout to_timeout(second: 5)

  # A client can send any text.
  @max_text_bytes 200

  @needed_for %{50 => 1, 95 => 20, 99 => 100}

  @failures [:jsonrpc_error, :tool_error, :exception]

  @doc "The outcomes of a call that failed."
  def failures, do: @failures

  @doc """
  What `reader`'s `on_node` returns on the node picked, or on each for `"all"`, as
  `{node, answer}`, and an error for each node without one.
  """
  def read(picked, reader, args, opts) do
    {nodes, errors} = resolve(picked)
    timeout = Keyword.get(opts, :timeout, @timeout)
    results = :erpc.multicall(nodes, reader, :on_node, args, timeout)
    answers = for {node, {:ok, answer}} <- Enum.zip(nodes, results), do: {to_string(node), answer}

    failed =
      for {node, {class, reason}} when class != :ok <- Enum.zip(nodes, results),
          do: %{node: to_string(node), error: error(class, reason, reader)}

    {answers, errors ++ failed}
  end

  @doc """
  `:ok` when each of a reader's tables has the column that its sort is by.

      iex> columns = %{failures: ~w[at name]}
      iex> Phantom.Dashboard.HistoryReader.check_sorts(%{failures: {"name", :asc}}, columns)
      :ok
      iex> Phantom.Dashboard.HistoryReader.check_sorts(%{failures: {"colour", :asc}}, columns)
      {:error, ~s(Can't sort by "colour", only by at, name.)}
  """
  def check_sorts(sorts, columns) do
    Enum.find_value(sorts, :ok, fn {table, {by, _direction}} ->
      if by not in columns[table],
        do: {:error, "Can't sort by #{inspect(by)}, only by #{Enum.join(columns[table], ", ")}."}
    end)
  end

  defp resolve("all"), do: {[node() | Node.list()], []}

  defp resolve(name) do
    case Enum.find([node() | Node.list()], &(to_string(&1) == name)) do
      nil -> {[], [%{node: name, error: "not connected"}]}
      node -> {[node], []}
    end
  end

  defp error(:error, {:erpc, :noconnection}, _reader), do: "not connected"
  defp error(:error, {:erpc, reason}, _reader), do: to_string(reason)

  defp error(:error, {:exception, :undef, [{reader, :on_node, _args, _location} | _]}, reader),
    do: "doesn't run this version of phantom_mcp_dashboard"

  # An exception's text can hold what a store was given.
  defp error(:error, {:exception, reason, stacktrace}, _reader),
    do: "couldn't read its history: #{Capture.error_class(:error, reason, stacktrace)}"

  defp error(class, _reason, _reader), do: "couldn't read its history: #{class}"

  @doc "The calls in this node's history, newest first, and how far back it goes."
  def on_node do
    {entries, history} = entries()
    %{calls: Enum.filter(entries, &(&1.method in Capture.calls())), history: history}
  end

  @doc "Every entry in this node's history, newest first, and how far back it goes."
  def entries do
    entries = Enum.sort_by(History.list(), & &1.at, :desc)

    {entries,
     %{
       oldest_at: oldest_at(entries),
       full: length(entries) >= History.max_entries(),
       recording_since: Capture.recording_since()
     }}
  end

  defp oldest_at([]), do: nil
  defp oldest_at(entries), do: List.last(entries).at

  @doc "Each node's history, from its answer."
  def histories(answers),
    do: for({node, answer} <- answers, do: Map.put(answer.history, :node, node))

  @doc """
  The time from which these histories have every call, or nil when one isn't recorded.

      iex> history = %{oldest_at: 5, full: false, recording_since: 3}
      iex> Phantom.Dashboard.HistoryReader.complete_since([history, %{history | recording_since: 1}])
      3
      iex> Phantom.Dashboard.HistoryReader.complete_since([%{history | full: true}])
      5
      iex> Phantom.Dashboard.HistoryReader.complete_since([history, %{history | recording_since: nil}])
      nil
  """
  def complete_since(histories) do
    if Enum.all?(histories, & &1.recording_since),
      do: histories |> Enum.map(&complete_from/1) |> Enum.max(fn -> nil end)
  end

  defp complete_from(%{full: true} = history), do: max(history.oldest_at, history.recording_since)
  defp complete_from(history), do: history.recording_since

  @doc """
  The share of answered calls that failed. One that asked the client a question isn't
  answered yet, so it's in neither part.

      iex> Phantom.Dashboard.HistoryReader.error_rate(%{ok: 3, tool_error: 1, input_required: 4})
      0.25

      iex> Phantom.Dashboard.HistoryReader.error_rate(%{input_required: 4})
      nil
  """
  def error_rate(outcomes) do
    answered = outcomes |> Map.delete(:input_required) |> Map.values() |> Enum.sum()
    failed = outcomes |> Map.take(@failures) |> Map.values() |> Enum.sum()
    if answered > 0, do: failed / answered
  end

  @doc """
  A percentile of sorted durations. With too few to have one, a slow call would read as a
  trend, so it's nil.

      iex> for percent <- [50, 95, 99], do: Phantom.Dashboard.HistoryReader.percentile(Enum.to_list(1..20), percent)
      [10, 19, nil]
  """
  def percentile(sorted, percent) do
    calls = length(sorted)
    if calls >= @needed_for[percent], do: Enum.at(sorted, ceil(calls * percent / 100) - 1)
  end

  @doc "A client's name and version, as it gave them, or nil without a name."
  def client(name, version),
    do: if(name = given(name), do: cut(String.trim("#{name} #{version}")))

  @doc """
  Who made a call: the principal that the host's router set, and the client's name. It has no
  version, so an update doesn't make another caller. Its `id` stands for both in an address, as
  a principal can be someone's email.

      iex> Phantom.Dashboard.HistoryReader.caller(%{principal: "user:ada", client_name: "acme"}).name
      "acme, user:ada"

      iex> Phantom.Dashboard.HistoryReader.caller(%{client_name: " "}).name
      "Gave no name"
  """
  def caller(entry) do
    client = given(entry[:client_name])
    principal = given(entry[:principal])
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({client, principal}))

    %{
      id: hash |> binary_part(0, 8) |> Base.encode16(case: :lower),
      name: Enum.join([cut(client || "Gave no name") | List.wrap(cut(principal))], ", ")
    }
  end

  @doc "A text that a client gave, or nil when it's blank."
  def given(nil), do: nil
  def given(text), do: if(String.trim(text) != "", do: text)

  @doc """
  The end of the ID of a call's session, or `:none` for a client that keeps none and sent no
  `mcp-session-id`: each of its requests has an ID of its own.
  """
  def end_of_session(entry) do
    cond do
      Request.modern?(entry[:protocol_version]) and !entry[:mcp_session_id] -> :none
      id = entry[:session_id] -> end_of_id(id)
      true -> nil
    end
  end

  @doc """
  The last 8 characters of a session's ID. Whoever has a whole one can use it.

      iex> Phantom.Dashboard.HistoryReader.end_of_id("019b4c1e-7a10-7000-8000-0000a90c11e2")
      "a90c11e2"

      iex> Phantom.Dashboard.HistoryReader.end_of_id("short-id")
      ""

  A client can choose its own, of any bytes, and a page can only show text:

      iex> Phantom.Dashboard.HistoryReader.end_of_id("made by the client" <> <<0xFF>>)
      ""
  """
  def end_of_id(id) when byte_size(id) > 8 do
    ending = binary_part(id, byte_size(id), -8)
    if String.printable?(ending), do: ending, else: ""
  end

  def end_of_id(_short), do: ""

  @doc """
  The first 8 characters of a task's ID. Whoever has a whole one can use it.

      iex> Phantom.Dashboard.HistoryReader.start_of_id("7f20c1d0-5a10-7000-8000-0000a90c11e2")
      "7f20c1d0"

      iex> Phantom.Dashboard.HistoryReader.start_of_id("short-id")
      ""
  """
  def start_of_id(id) when byte_size(id) > 8, do: :binary.copy(String.byte_slice(id, 0, 8))
  def start_of_id(_short), do: ""

  @doc "The start of a text that a client can make as long as it wants."
  def cut(text, max_bytes \\ @max_text_bytes)

  # Copied, as a part of a string keeps all of it in memory.
  def cut(text, max_bytes) when is_binary(text) and byte_size(text) > max_bytes,
    do: :binary.copy(String.byte_slice(text, 0, max_bytes)) <> "…"

  def cut(text, _max_bytes), do: text
end
