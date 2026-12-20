defmodule AgentBank.MixProject do
  use Mix.Project

  def project do
    [
      app: :agent_bank,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {AgentBank.Application, []}]
  end

  defp deps do
    [
      tmex_agents_dep(),
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end

  # TMEX_AGENTS_PATH points at a local tmex_agents checkout (the Codex
  # handler is not on its main branch yet).
  defp tmex_agents_dep do
    case System.get_env("TMEX_AGENTS_PATH") do
      nil -> {:tmex_agents, github: "joshrotenberg/tmex_agents", branch: "feat/codex-handler"}
      path -> {:tmex_agents, path: path}
    end
  end
end
