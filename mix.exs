defmodule GenAgentServer.MixProject do
  use Mix.Project

  @version "0.7.1"
  @source_url "https://github.com/genagent/gen_agent_server"

  def project do
    [
      app: :gen_agent_server,
      version: @version,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      dialyzer: [
        plt_file: {:no_warn, "_build/dev/dialyxir_#{System.otp_release()}.plt"},
        plt_add_apps: [:mix]
      ],
      description:
        "A general agent runner on GenAgent: personas, persistent agents, jobs, and an optional MCP interface.",
      source_url: @source_url,
      package: package(),
      docs: docs()
    ]
  end

  def cli, do: [preferred_envs: [quality: :test]]

  defp aliases do
    [
      quality: [
        "hex.audit",
        "deps.unlock --check-unused",
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "test --warnings-as-errors",
        "gas.contract"
      ],
      "quality.types": ["dialyzer"],
      # The bin/gas contract checks: the job watcher and the provider hook
      # command against loopback HTTP servers.
      "gas.contract": [
        "cmd python3 -I test/gas_watch_test.py",
        "cmd python3 -I test/gas_hook_test.py"
      ]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md",
        "guides/library.md",
        "guides/mcp-server.md",
        "guides/plugins.md",
        "docs/LAYERING.md",
        "CHANGELOG.md"
      ],
      groups_for_extras: [
        Guides: ~r{guides/},
        Design: ["docs/LAYERING.md"]
      ]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => @source_url <> "/blob/main/CHANGELOG.md",
        "Docs" => "https://hexdocs.pm/gen_agent_server"
      },
      # Beyond the standard set: priv holds the bundled default config that
      # `mix gen_agent_server.serve` reads at runtime; bin/gas is the client
      # and the provider hook command the server points agents at; the
      # README links docs/LAYERING.md.
      files:
        ~w(lib priv bin/gas .formatter.exs mix.exs README.md LICENSE CHANGELOG.md docs/LAYERING.md)
    ]
  end

  # Library-style: no application callback. Add GenAgentServer to your own
  # supervision tree, or run `mix gen_agent_server.serve`.
  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      gen_agent_dep(:gen_agent, "~> 0.15.0", "", []),
      {:telemetry, "~> 1.0"},
      # Backends are optional: install the ones you use.
      gen_agent_dep(:gen_agent_claude, "~> 0.9.0", "integrations/claude", optional: true),
      gen_agent_dep(:gen_agent_codex, "~> 0.11.1", "integrations/codex", optional: true),
      # Each history reader can be used independently of the live backend.
      {:claude_wrapper, "~> 0.24.0", optional: true},
      {:codex_wrapper, "~> 0.13.0", optional: true},
      # MCP interface (stdio + HTTP) is optional.
      {:snodo, "~> 0.5.0", optional: true},
      # Process-group kill for Claude CLI turns (interrupt, watchdog, stop).
      {:forcola, "~> 0.12", optional: true},
      # SQLite task store (--task-state) is optional.
      {:exqlite, "~> 0.33", optional: true},
      {:ex_doc, "~> 0.35", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  # Released packages by default. Set GEN_AGENT_PATH to a gen_agent checkout
  # (for example GEN_AGENT_PATH=../gen_agent) to develop against its sources.
  defp gen_agent_dep(app, requirement, subdir, opts) do
    case System.get_env("GEN_AGENT_PATH") do
      nil -> {app, requirement, opts}
      "" -> {app, requirement, opts}
      root -> {app, [path: Path.join(root, subdir)] ++ opts}
    end
  end
end
