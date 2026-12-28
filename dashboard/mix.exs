defmodule Phantom.Dashboard.MixProject do
  use Mix.Project

  @source_url "https://github.com/dbernheisel/phantom_mcp"

  def project do
    [
      app: :phantom_mcp_dashboard,
      version: "0.1.0",
      elixir: "~> 1.19",
      description: "Phantom's Runtime Dashboard: a read-only Phoenix LiveView of a running node",
      deps: deps(),
      docs: docs(),
      elixirc_paths: elixirc_paths(Mix.env()),
      package: package(),
      source_url: @source_url
    ]
  end

  def application do
    [mod: {Phantom.Dashboard.Application, []}, extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      phantom_mcp(),
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.0"},
      {:lumis, "~> 0.10", optional: true},
      {:lumis_wasm_sql, "~> 0.26.0", optional: true},
      {:phoenix_live_dashboard, "~> 0.8.5 or ~> 0.9", optional: true},
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:lazy_html, "~> 0.1", only: :test},
      {:broadway, "~> 1.0", only: :test},
      {:oban, "~> 2.20", only: :test},
      {:oban_met, "~> 1.0", only: :test},
      {:ecto_sqlite3, "~> 0.22", only: :test},
      {:ecto_psql_extras, "~> 0.8", only: :test},
      {:ecto_sqlite3_extras, "~> 1.2", only: :test}
    ]
  end

  # In this repository, the phantom_mcp beside it. The Hex package has no such
  # folder and takes the release, as does HEX_BUILD=1, for `mix hex.build`.
  defp phantom_mcp do
    if System.get_env("HEX_BUILD") != "1" and
         File.exists?(Path.expand("../lib/phantom/tools/runtime.ex", __DIR__)),
       do: {:phantom_mcp, path: ".."},
       else: {:phantom_mcp, "~> 0.10.0-rc.2"}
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
      extras: ["README.md", "CHANGELOG.md"],
      # The pages are grouped as in the dashboard's sidebar.
      groups_for_modules: [
        Setup: [Phantom.Dashboard.Router],
        "Call History": ~r/^Phantom\.Dashboard\.History/,
        "Pages - Start": [Phantom.Dashboard.WorthALook],
        "Pages - MCP": [
          Phantom.Dashboard.Calls,
          Phantom.Dashboard.Clients,
          Phantom.Dashboard.Registry,
          Phantom.Dashboard.Tasks,
          Phantom.Dashboard.A2A,
          Phantom.Dashboard.AuthFailures,
          Phantom.Dashboard.SessionTrace
        ],
        "Pages - Node": [
          Phantom.Dashboard.Overview,
          Phantom.Dashboard.System,
          Phantom.Dashboard.OS
        ],
        "Pages - Processes": [
          Phantom.Dashboard.Processes,
          Phantom.Dashboard.Supervisors,
          Phantom.Dashboard.ETS,
          Phantom.Dashboard.Ports
        ],
        "Pages - Activity": [
          Phantom.Dashboard.Errors,
          Phantom.Dashboard.CallLatency,
          Phantom.Dashboard.Metrics,
          Phantom.Dashboard.Trace
        ],
        "Pages - Libraries": [
          Phantom.Dashboard.Phoenix,
          Phantom.Dashboard.DBPool,
          Phantom.Dashboard.DBStats,
          Phantom.Dashboard.Oban,
          Phantom.Dashboard.Broadway
        ]
      ],
      before_closing_body_tag: %{html: @mermaidjs}
    ]
  end

  defp package do
    [
      maintainers: ["David Bernheisel"],
      licenses: ["MIT"],
      files: ~w[lib assets .formatter.exs mix.exs README.md LICENSE CHANGELOG.md],
      links: %{"GitHub" => @source_url}
    ]
  end
end
