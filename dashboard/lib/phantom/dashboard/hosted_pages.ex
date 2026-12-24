defmodule Phantom.Dashboard.HostedPages do
  @moduledoc false
  # The pages made for LiveDashboard that the application lists: modules that
  # implement Phoenix.LiveDashboard.PageBuilder, which only they need.

  alias Phoenix.LiveDashboard.SystemInfo

  @compile {:no_warn_undefined, [SystemInfo]}

  @group "LiveDashboard"
  @default_timeout to_timeout(second: 5)

  @doc "The pages listed in the router's `:additional_pages`, as LiveDashboard takes them."
  def normalize!(pages) do
    unless Keyword.keyword?(pages), do: raise_not_pages(pages)

    Enum.map(pages, fn
      {path, {module, opts}} when is_atom(path) and is_atom(module) ->
        {path, module, opts}

      {path, module} when is_atom(path) and is_atom(module) ->
        {path, module, []}

      other ->
        raise_not_pages(other)
    end)
  end

  defp raise_not_pages(other) do
    raise ArgumentError,
          ":additional_pages must be a keyword list of {path, module} or " <>
            "{path, {module, opts}}, got: #{inspect(other)}"
  end

  @doc "Each page with its session, as its `init/1` returns it, for the dashboard's own session."
  def init(pages) do
    for {path, module, opts} <- pages do
      {session, requirements} =
        case module.init(opts) do
          {:ok, session} -> {session, []}
          {:ok, session, requirements} -> {session, requirements}
        end

      %{path: path, module: module, session: session, requirements: requirements}
    end
  end

  @doc "The pages for the sidebar, as they say they are on `node`, or why it can't tell."
  def menu(pages, node, runtime_opts)
  def menu([], _node, _runtime_opts), do: {:ok, []}

  def menu(pages, node, runtime_opts) do
    with {:ok, capabilities} <- capabilities(pages, node, runtime_opts),
         do: {:ok, Enum.flat_map(pages, &menu_page(&1, menu_link(&1, capabilities)))}
  end

  # LiveDashboard waits forever for a node that doesn't answer.
  defp capabilities(pages, node, runtime_opts) do
    args = [node, pages |> Enum.flat_map(& &1.requirements) |> Enum.uniq()]
    timeout = runtime_opts[:timeout] || @default_timeout

    case :erpc.multicall([node()], SystemInfo, :node_capabilities, args, timeout) do
      [{:ok, capabilities}] -> {:ok, capabilities}
      [_failed] -> {:error, "#{node} didn't answer."}
    end
  end

  defp menu_link(page, capabilities), do: page.module.menu_link(page.session, capabilities)

  defp menu_page(_page, :skip), do: []
  defp menu_page(page, {:ok, title}), do: [entry(page, title)]

  defp menu_page(page, {:disabled, title}),
    do: [page |> entry(title) |> Map.put(:unavailable, "The page says it can't be shown.")]

  defp menu_page(page, {:disabled, title, more_info_url}) do
    [page] = menu_page(page, {:disabled, title})
    [Map.put(page, :more_info_url, more_info_url)]
  end

  defp entry(page, title),
    do: %{path: "pages/#{page.path}", title: title, group: @group, hosted: page.path}
end
