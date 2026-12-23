defmodule Phantom.MixProject do
  use Mix.Project

  def project do
    [
      compilers: Mix.compilers(),
      app: :phantom_mcp,
      description: "Elixir MCP (Model Context Protocol) and A2A server library with Plug",
      deps: deps(),
      dialyzer: [plt_add_apps: [:ex_unit]],
      docs: docs(),
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      escript: escript(Mix.env()),
      package: package(),
      start_permanent: Mix.env() == :prod,
      # CI runs these with `elixir`, as a project that depends on Phantom.
      test_ignore_filters: [~r"^test/smoke/"],
      version: "0.10.0-rc.1",
      source_url: "https://github.com/dbernheisel/phantom_mcp"
    ]
  end

  def cli do
    [
      preferred_envs: [tidewave: :test, format: :test]
    ]
  end

  def application do
    [
      mod: {Phantom.Application, []},
      extra_applications: [:logger, :ssl | extra_applications(Mix.env())]
    ]
  end

  # The test app's session store (`Test.SessionStore`) uses Mnesia.
  defp extra_applications(env) when env in [:dev, :test], do: [:mnesia]
  defp extra_applications(_env), do: []

  defp elixirc_paths(:test), do: ["lib", "test/support", "test/conformance", "test/acts"]

  defp elixirc_paths(:stdio), do: ["lib", "test/support/app"]

  defp elixirc_paths(_), do: ["lib"]

  defp escript(:stdio), do: [main_module: Test.Stdio, app: nil]
  defp escript(_), do: []

  defp deps do
    [
      {:plug, "~> 1.0"},
      {:telemetry, "~> 1.0"},
      {:phoenix_pubsub, "~> 2.0", optional: true, only: [:dev, :test, :prod, :stdio]},
      {:uuid_v7, "~> 0.6"},
      {:yamerl, "~> 0.10", optional: true},
      # Phantom.Webhook.Client.Mint, the default client for A2A push
      # notifications and Events webhooks
      {:mint, "~> 1.10", optional: true},
      # Phantom.Tracker, session metadata, events and webhook deliveries
      # across the cluster
      {:group, "~> 0.3.2"},
      # Phantom.A2A.Client
      {:req, "~> 0.5", optional: true},
      # runtime_oban's queries. Oban brings it.
      {:ecto, "~> 3.12", optional: true},
      ## Test
      {:phoenix_live_view, "~> 1.0", only: [:dev, :test, :stdio]},
      {:ex_doc, "~> 0.31", only: :dev, warn_if_outdated: true, runtime: false},
      {:tidewave, "~> 0.5", only: [:dev, :test], warn_if_outdated: true},
      {:makeup_javascript, "~> 0.1", only: :dev},
      {:phoenix_live_reload, "~> 1.5", only: [:dev, :test, :stdio]},
      {:bandit, "~> 1.0", only: [:dev, :test]},
      # runtime_db_pool's tests run a real pool over a stub connection
      {:db_connection, "~> 2.0", only: :test},
      # runtime_oban's tests run Oban over SQLite, with and without Met
      {:oban, "~> 2.20", only: :test},
      {:oban_met, "~> 1.0", only: :test},
      {:ecto_sqlite3, "~> 0.22", only: :test},
      # runtime_metrics' tests read real metric definitions
      {:telemetry_metrics, "~> 1.0", only: :test}
    ]
  end

  defp package do
    [
      name: :phantom_mcp,
      maintainers: ["David Bernheisel"],
      licenses: ["MIT"],
      files: ~w[lib priv .formatter.exs mix.exs README.md LICENSE CHANGELOG.md assets/*.png],
      links: %{
        "MCP Specification" => "https://modelcontextprotocol.io",
        "MCP Inspector" => "https://github.com/modelcontextprotocol/inspector",
        "A2A Specfiication" => "https://a2a-protocol.org/",
        "GitHub" => "https://github.com/dbernheisel/phantom_mcp"
      }
    ]
  end

  @mermaidjs """
  <script defer src="https://cdn.jsdelivr.net/npm/mermaid@10.2.3/dist/mermaid.min.js"></script>
  <script>
    let initialized = false;

    window.addEventListener("exdoc:loaded", () => {
      if (!initialized) { mermaid.initialize({
          startOnLoad: false,
          theme: document.body.className.includes("dark") ? "dark" : "default"
        });
        initialized = true;
      }

      let id = 0;
      for (const codeEl of document.querySelectorAll("pre code.mermaid")) {
        const preEl = codeEl.parentElement;
        const graphDefinition = codeEl.textContent;
        const graphEl = document.createElement("div");
        const graphId = "mermaid-graph-" + id++;
        mermaid.render(graphId, graphDefinition).then(({svg, bindFunctions}) => {
          graphEl.innerHTML = svg;
          bindFunctions?.(graphEl);
          preEl.insertAdjacentElement("afterend", graphEl);
          preEl.remove();
        });
      }
    });
  </script>
  """

  defp docs do
    [
      main: "readme",
      extras: [
        "README.md",
        "guides/getting_started.md",
        "guides/tools.md",
        "guides/prompts.md",
        "guides/resources.md",
        "guides/authentication.md",
        "guides/elicitation.md",
        "guides/testing.md",
        "guides/deployment.md",
        "guides/runtime_tools.md",
        "guides/protocol_support.md",
        "guides/tasks.md",
        "guides/skills.md",
        "guides/events.md",
        "guides/mcp_apps.md",
        "guides/oauth_client_credentials.md",
        "guides/a2a.md",
        "CHANGELOG.md"
      ],
      groups_for_extras: [
        "Getting Started": ["README.md", "guides/getting_started.md"],
        Guides:
          ~r"guides/(tools|prompts|resources|authentication|elicitation|testing|deployment|runtime_tools)\.md",
        "MCP Extensions": ~r"guides/(tasks|skills|events|mcp_apps|oauth_client_credentials)\.md",
        A2A: ["guides/a2a.md"],
        Reference: ["guides/protocol_support.md", "CHANGELOG.md"]
      ],
      groups_for_modules: [
        Infra: [Phantom.Plug, Phantom.Stdio, Phantom.Tracker, Phantom.Cache],
        MCP:
          ~r/^Phantom\.(?!A2A|App|UI$|Tasks$|Skill$|Event|Cache|ErrorWrapper|Plug|Request|Router|Test|Tracker|Stdio|Tools)/,
        "MCP Extension - Tasks": [Phantom.Tasks],
        "MCP Extension - UI": ~r/^Phantom\.(App|UI$)/,
        "MCP Extension - Skills": [Phantom.Skill],
        "MCP Extension - Events": ~r/^Phantom\.Event/,
        A2A: ~r/^Phantom\.A2A/,
        "Runtime Tools": ~r/^Phantom\.Tools/
      ],
      assets: %{"assets" => "assets"},
      before_closing_body_tag: %{html: @mermaidjs}
    ]
  end
end
