defmodule Phantom.Dashboard.PageNotFound do
  @moduledoc false
  defexception [:page, plug_status: 404]

  @impl true
  def message(%{page: page}), do: "the Runtime Dashboard has no page #{inspect(page)}"
end
