defmodule Phantom.DashboardTest.HelpersRouter do
  # With path helpers, as `use Phoenix.Router` has them by default.
  use Phoenix.Router, helpers: true

  import Phantom.Dashboard.Router

  runtime_dashboard "/runtime"
  runtime_dashboard "/other", live_session_name: :other_dashboard
end
