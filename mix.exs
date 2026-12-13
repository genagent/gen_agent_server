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
      description:
        "A general agent runner on GenAgent: personas, persistent agents, jobs, and an optional MCP interface.",
      source_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "docs/LAYERING.md", "LICENSE"]]
    ]
  end

  # Library-style: no application callback. Add GenAgentServer to your own
  # supervision tree, or run `mix gen_agent_server.serve`.
  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # override: gen_agent_codex 0.11 declares gen_agent only up to 0.14.
      # Drop it once a Codex adapter release allows 0.15.
      gen_agent_dep(:gen_agent, "~> 0.15.0", "", override: true),
      {:telemetry, "~> 1.0"},
      # Backends are optional: install the ones you use.
      gen_agent_dep(:gen_agent_claude, "~> 0.9.0", "integrations/claude", optional: true),
      gen_agent_dep(:gen_agent_codex, "~> 0.11.0", "integrations/codex", optional: true),
      # MCP interface (stdio + HTTP) is optional.
      {:snodo, "~> 0.5.0", optional: true},
      # Process-group kill for Claude CLI turns (interrupt, watchdog, stop).
      {:forcola, "~> 0.12", optional: true},
      {:ex_doc, "~> 0.35", only: :dev, runtime: false}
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
