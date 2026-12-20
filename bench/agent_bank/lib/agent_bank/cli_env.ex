defmodule AgentBank.CliEnv do
  @moduledoc """
  Launch settings both backends share, so a comparison differs only in how
  the CLI is driven: the same private config directories as tmex_agents,
  the same allow lists and sandbox, the same `bank` MCP server and the same
  `PermissionRequest` answer format.
  """

  alias AgentBank.Backend

  @claude_allowed ~w(Read Grep Glob mcp__bank)
  @unset ~w(CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID AI_AGENT ANTHROPIC_BASE_URL
            ANTHROPIC_MODEL CLAUDE_CODE_EFFORT_LEVEL TMUX CODEX_THREAD_ID CODEX_SANDBOX
            CODEX_SANDBOX_NETWORK_DISABLED)

  @doc "Path of an executable on PATH."
  @spec find!(String.t()) :: String.t()
  def find!(prog), do: System.find_executable(prog) || raise("#{prog} not found on PATH")

  @doc "Claude's private config directory (shared with tmex_agents)."
  def claude_config_dir,
    do: System.get_env("AGENT_BANK_CLAUDE_CONFIG_DIR") || TmexAgents.Claude.default_config_dir()

  @doc "Codex's private home (shared with the tmex_agents Codex handler)."
  def codex_home do
    System.get_env("AGENT_BANK_CODEX_HOME") ||
      Path.join([
        System.get_env("XDG_STATE_HOME") || Path.expand("~/.local/state"),
        "tmex_agents",
        "codex-live"
      ])
  end

  defp unset_env, do: Enum.map(@unset, &{&1, false})

  @doc "Port environment for a headless Claude turn."
  def claude_env(ctx) do
    unset_env() ++
      [
        {"CLAUDE_CONFIG_DIR", claude_config_dir()},
        {"DISABLE_AUTOUPDATER", "1"},
        {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1"},
        {"CLAUDE_CODE_DISABLE_AUTO_MEMORY", "1"}
      ] ++ Enum.to_list(Backend.hook_env(ctx))
  end

  @doc "Port environment for a headless Codex turn."
  def codex_env(ctx) do
    unset_env() ++ [{"CODEX_HOME", codex_home()}] ++ Enum.to_list(Backend.hook_env(ctx))
  end

  @doc "Claude permission flags: ask through the hook, or deny outside the allow list."
  def claude_permission_args(spec) do
    mode = if spec.approvals == :deny, do: "dontAsk", else: "default"
    ["--permission-mode", mode] ++ Enum.map(@claude_allowed, &("--allowedTools=" <> &1))
  end

  @doc "The allow list given to Claude agents."
  def claude_allowed, do: @claude_allowed

  @doc "Write the per-agent Claude settings file (PermissionRequest hook)."
  @spec claude_settings(Backend.ctx()) :: Path.t()
  def claude_settings(ctx) do
    dir = agent_dir(ctx)

    hooks = %{
      "PermissionRequest" => [
        %{
          "hooks" => [
            %{
              "type" => "command",
              "command" => Backend.hook_command(ctx, "PermissionRequest"),
              "timeout" => 600
            }
          ]
        }
      ]
    }

    file = Path.join(dir, "settings.json")
    File.write!(file, JSON.encode!(%{"hooks" => hooks}))
    file
  end

  defp agent_dir(ctx) do
    dir = Path.join(Path.dirname(ctx.socket), "agent-" <> ctx.name)
    File.mkdir_p!(dir)
    dir
  end

  @doc "Claude session file for `cwd` and `session_id`."
  def claude_transcript(cwd, sid) do
    {:ok, real} = TmexAgents.Claude.realpath(cwd)
    TmexAgents.Claude.session_file(claude_config_dir(), real, sid)
  end

  @doc "Codex rollout file for a thread id, once it exists."
  def codex_transcript(tid) do
    Path.join([codex_home(), "sessions", "*", "*", "*", "rollout-*-#{tid}.jsonl"])
    |> Path.wildcard()
    |> List.first()
  end

  @doc "`-c` overrides for a Codex agent: effort, sandbox, approvals, bank MCP server."
  def codex_config_args(spec, ctx) do
    approval = if spec.approvals == :deny, do: "never", else: "on-request"
    srv = Backend.mcp_server(ctx)

    env =
      srv["env"]
      |> Enum.map_join(",", fn {k, v} -> "#{k}=#{toml(v)}" end)

    effort = if spec.effort, do: ["-c", "model_reasoning_effort=#{toml(spec.effort)}"], else: []

    effort ++
      [
        "-c",
        ~s(sandbox_mode="read-only"),
        "-c",
        "approval_policy=#{toml(approval)}",
        "-c",
        "mcp_servers.bank.command=#{toml(srv["command"])}",
        "-c",
        "mcp_servers.bank.args=[" <> Enum.map_join(srv["args"], ",", &toml/1) <> "]",
        "-c",
        "mcp_servers.bank.env={#{env}}"
      ]
  end

  defp toml(s), do: JSON.encode!(to_string(s))

  @doc """
  Make sure Codex's home has the bank hooks (`PermissionRequest`,
  `SessionStart`). The client does nothing outside the bank (no
  `AGENT_BANK_TOKEN`), so other runs in the same home are unaffected.
  """
  @spec ensure_codex_hooks() :: :ok | {:error, term()}
  def ensure_codex_hooks do
    file = Path.join(codex_home(), "hooks.json")

    current =
      with {:ok, bin} <- File.read(file),
           {:ok, %{} = m} <- JSON.decode(bin),
           do: m,
           else: (_ -> %{})

    hooks = Map.get(current, "hooks", %{})

    hooks =
      Enum.reduce(~w(PermissionRequest SessionStart), hooks, fn ev, acc ->
        cmd = "python3 -I #{Backend.sh(Backend.client())} hook #{ev}"
        entry = %{"hooks" => [%{"type" => "command", "command" => cmd, "timeout" => 600}]}
        list = Map.get(acc, ev, [])

        list =
          if Enum.any?(list, &String.contains?(inspect(&1), "bank_client.py")),
            do:
              Enum.map(
                list,
                &if(String.contains?(inspect(&1), "bank_client.py"), do: entry, else: &1)
              ),
            else: list ++ [entry]

        Map.put(acc, ev, list)
      end)

    updated = Map.put(current, "hooks", hooks)

    if updated == current do
      :ok
    else
      File.mkdir_p!(codex_home())
      File.write(file, JSON.encode!(updated))
    end
  end

  @doc "The PermissionRequest hook output for a decision (same shape on both CLIs)."
  def permission_output(_provider, :allow),
    do:
      JSON.encode!(%{
        "hookSpecificOutput" => %{
          "hookEventName" => "PermissionRequest",
          "decision" => %{"behavior" => "allow"}
        }
      })

  def permission_output(_provider, :deny) do
    JSON.encode!(%{
      "hookSpecificOutput" => %{
        "hookEventName" => "PermissionRequest",
        "decision" => %{"behavior" => "deny", "message" => "Denied by the agent bank."}
      }
    })
  end
end
