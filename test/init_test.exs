defmodule GenAgentServer.InitTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureIO

  alias Mix.Tasks.GenAgentServer.Init

  @moduletag :tmp_dir
  @id "gen-agent-runner@gen-agent-server-local"
  @market "gen-agent-server-local"
  @url "http://127.0.0.1:4790/mcp"

  defp dir(tmp, host), do: Path.join([tmp, "gen_agent_server", "marketplace", host])

  defp read(tmp, host, path) do
    Path.join(dir(tmp, host), path) |> File.read!() |> JSON.decode!()
  end

  defp install(tmp, args, opts \\ []) do
    find = fn exe -> if exe in Keyword.get(opts, :hosts, ~w(claude codex)), do: exe end

    cmd = fn host, args ->
      send(self(), {host, args})

      entries =
        if opts[:registered],
          do: [
            %{
              "name" => @market,
              "path" => dir(tmp, host),
              "source" => "directory",
              "root" => opts[:other_root] || dir(tmp, host)
            }
          ],
          else: []

      case {host, args} do
        {"claude", ~w(plugin marketplace list --json)} ->
          {JSON.encode!(entries), 0}

        {"codex", ~w(plugin marketplace list --json)} ->
          {JSON.encode!(%{marketplaces: entries}), 0}

        {"claude", ~w(plugin list --json)} ->
          existing = if opts[:registered], do: [%{id: @id, scope: "user"}], else: []
          {JSON.encode!(opts[:plugins] || existing), 0}

        _ ->
          {"", opts[:status] || 0}
      end
    end

    capture_io(fn -> assert :ok = Init.install(args, find, cmd, tmp) end)
  end

  test "dry run shows the plan without touching either client or disk", %{tmp_dir: tmp} do
    output = install(tmp, ["--dry-run"])
    assert output =~ @id
    assert output =~ ".agents/plugins/marketplace.json"
    assert output =~ ".claude-plugin/marketplace.json"
    assert output =~ "--stdio"
    assert File.ls!(tmp) == []
    refute_received {_, _}
  end

  test "both hosts get a private plugin that can run from a cache", %{tmp_dir: tmp} do
    install(tmp, [])

    for host <- ~w(claude codex) do
      path = dir(tmp, host)
      assert_received {^host, ["plugin", "marketplace", "add", ^path | _]}

      assert %{
               "command" => command,
               "args" => ["--stdio"],
               "env" => %{"GEN_AGENT_SERVER_HOME" => home}
             } =
               read(tmp, host, "plugin/.mcp.json")["mcpServers"]["agents"]

      assert command == Path.expand("plugin/bin/gen-agent-server")
      assert System.find_executable(command)
      assert home == File.cwd!()

      assert File.read!(Path.join(path, "plugin/skills/agent-runner/SKILL.md")) ==
               File.read!("plugin/skills/agent-runner/SKILL.md")
    end

    assert_received {"claude", ["plugin", "install", @id, "--scope", "user", "--json"]}
    assert_received {"codex", ["plugin", "add", @id, "--json"]}

    assert [%{"source" => "./plugin"}] =
             read(tmp, "claude", ".claude-plugin/marketplace.json")["plugins"]

    assert [%{"source" => %{"path" => "./plugin", "source" => "local"}}] =
             read(tmp, "codex", ".agents/plugins/marketplace.json")["plugins"]
  end

  test "switching to a shared runner refreshes both caches without embedding a token", %{
    tmp_dir: tmp
  } do
    token = Path.join(tmp, "runner token")
    File.write!(token, "private-credential")

    versions = fn ->
      for host <- ~w(claude codex),
          do: read(tmp, host, "plugin/.#{host}-plugin/plugin.json")["version"]
    end

    install(tmp, [])
    before = versions.()
    args = ["--connect", @url, "--token-file", token]
    refute install(tmp, args, registered: true) =~ "private-credential"
    assert_received {"claude", ["plugin", "marketplace", "update", @market, "--json"]}
    assert_received {"claude", ["plugin", "update", @id, "--scope", "user", "--json"]}

    for host <- ~w(claude codex) do
      assert read(tmp, host, "plugin/.mcp.json")["mcpServers"]["agents"]["args"] == args

      for path <- Path.wildcard(dir(tmp, host) <> "/**", match_dot: true), File.regular?(path) do
        refute File.read!(path) =~ "private-credential"
      end
    end

    updated = versions.()
    assert Enum.all?(Enum.zip(before, updated), fn {a, b} -> a != b end)
    install(tmp, args, registered: true)
    assert versions.() == updated
  end

  test "default skips missing hosts and explicit selection requires the CLI", %{tmp_dir: tmp} do
    install(tmp, [], hosts: ["codex"])
    assert File.dir?(dir(tmp, "codex"))
    refute File.exists?(dir(tmp, "claude"))

    assert_raise Mix.Error, ~r/not found|no requested/, fn ->
      install(tmp, ~w(--host claude), hosts: ["codex"])
    end

    assert_raise Mix.Error, ~r/--host/, fn -> install(tmp, ~w(--host other)) end
  end

  test "refuses incomplete or unsafe connection settings before invoking hosts", %{tmp_dir: tmp} do
    token = Path.join(tmp, "runner")
    File.write!(token, "test")

    for args <- [
          ["--connect", @url],
          ["--token-file", token],
          ["--connect", @url, "--token-file", token <> ".absent"],
          ["--connect", @url <> "?key=secret", "--token-file", token],
          ["--connect", "http://example.org/mcp", "--token-file", token]
        ] do
      assert_raise Mix.Error, fn -> install(tmp, args) end
    end

    assert_raise Mix.Error, ~r/default admin token/, fn ->
      install(tmp, ["--connect", @url, "--token-file", "~/.config/gen_agent_server/token"])
    end

    refute_received {_, _}
  end

  test "preserves unrelated files and conflicting marketplace registrations", %{tmp_dir: tmp} do
    path = dir(tmp, "claude")
    File.mkdir_p!(path)
    File.write!(Path.join(path, "keep"), "untouched")
    assert_raise Mix.Error, ~r/unmanaged/, fn -> install(tmp, []) end
    assert File.ls!(path) == ["keep"]

    assert_raise Mix.Error, ~r/elsewhere/, fn ->
      install(tmp, ~w(--host codex), registered: true, other_root: path)
    end

    refute File.exists?(dir(tmp, "codex"))
  end

  test "protects the existing Claude plugin and respects disabled installs", %{tmp_dir: tmp} do
    old = %{id: "gen-agent-runner@gen-agent-server", enabled: true}
    assert_raise Mix.Error, ~r/disable the original/, fn -> install(tmp, [], plugins: [old]) end
    disabled = %{id: @id, scope: "user", enabled: false}
    assert_raise Mix.Error, ~r/is disabled/, fn -> install(tmp, [], plugins: [disabled]) end
    refute File.exists?(dir(tmp, "claude"))
  end

  test "a failed host stops registration and the partial install can be retried", %{tmp_dir: tmp} do
    assert_raise Mix.Error, ~r/exited 7/, fn -> install(tmp, [], status: 7) end
    refute_received {"codex", _}
    assert File.exists?(dir(tmp, "claude"))
    install(tmp, [])
    assert_received {"codex", ["plugin", "add", @id, "--json"]}
  end
end
