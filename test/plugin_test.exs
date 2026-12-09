defmodule GenAgentServer.PluginTest do
  use ExUnit.Case, async: true

  defp read_json(path), do: path |> File.read!() |> JSON.decode!()

  test "both clients install the same plugin and discover the shared skill" do
    claude = read_json("plugin/.claude-plugin/plugin.json")
    codex = read_json("plugin/.codex-plugin/plugin.json")

    assert %{"name" => "gen-agent-runner", "version" => version} = claude
    assert %{"name" => "gen-agent-runner", "version" => ^version} = codex
    assert {:ok, _} = Version.parse(version)
    assert Path.expand(codex["skills"], "plugin") == Path.expand("plugin/skills")
    assert File.regular?("plugin/skills/agent-runner/SKILL.md")
  end

  test "the delegation skill names tools in the MCP catalog" do
    ["", frontmatter, body] =
      File.read!("plugin/skills/agent-runner/SKILL.md") |> String.split("---\n", parts: 3)

    assert frontmatter =~ ~r/^name: agent-runner$/m
    assert frontmatter =~ ~r/^description: \S/m

    # Standalone tool names use inline code. Exclude the server and argument names.
    named =
      ~r/`([a-z][a-z_]*)`/
      |> Regex.scan(body, capture: :all_but_first)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(&(&1 in ~w(agents job_id)))

    assert {:ok, client} = Snodo.Client.direct(GenAgentServer.MCP.runtime())
    assert {:ok, tools} = Snodo.Client.list_tools(client)
    assert ~w(run submit job_wait persona_list) -- named == []
    assert named -- Enum.map(tools, & &1["name"]) == []
  end
end
