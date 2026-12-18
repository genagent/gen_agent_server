defmodule GenAgentServer.MixProject do
  use Mix.Project

  @version "0.7.0"
  @source_url "https://github.com/genagent/gen_agent_server"

  def project do
    [
      app: :gen_agent_server,
      version: @version,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: [
        plt_file: {:no_warn, "_build/dev/dialyxir_#{System.otp_release()}.plt"},
        plt_add_apps: [:mix, :ex_unit]
      ],
      description:
        "A general agent runner on GenAgent: personas, persistent agents, jobs, and an optional MCP interface.",
      source_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        extras: ["README.md", "CHANGELOG.md", "docs/LAYERING.md", "LICENSE"]
      ]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
      files: ~w(lib bin priv mix.exs README.md CHANGELOG.md LICENSE docs/LAYERING.md)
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
