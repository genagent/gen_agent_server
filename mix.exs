defmodule GenAgentServer.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :gen_agent_server,
      version: @version,
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "A general agent runner on GenAgent: personas, persistent agents, jobs, and an optional MCP interface.",
      docs: [main: "readme", extras: ["README.md"]]
    ]
  end

  # Library-style: no application callback. Add GenAgentServer to your own
  # supervision tree, or run `mix gen_agent_server.serve`.
  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:gen_agent, path: "../gen_agent"},
      {:telemetry, "~> 1.0"},
      # Backends are optional: install the ones you use.
      {:gen_agent_claude, path: "../gen_agent/integrations/claude", optional: true},
      {:gen_agent_codex, path: "../gen_agent/integrations/codex", optional: true},
      # MCP interface (stdio + HTTP) is optional.
      {:snodo, "~> 0.5.0", optional: true},
      # Process-group kill for Claude CLI turns (interrupt, watchdog, stop).
      {:forcola, "~> 0.7.0", optional: true},
      {:ex_doc, "~> 0.35", only: :dev, runtime: false}
    ]
  end
end
