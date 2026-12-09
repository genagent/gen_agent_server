defmodule GenAgentServer.MCP.References do
  @moduledoc "Human/agent-readable option references per backend, served by the options_reference tool."

  def get("claude") do
    %{
      "model" => "alias or id: haiku, sonnet, opus, claude-...",
      "fallback_model" => "string",
      "effort" => "low | medium | high | xhigh | max",
      "max_thinking_tokens" => "integer",
      "system_prompt" => "replaces the default system prompt",
      "append_system_prompt" => "appended to the default",
      "tools" =>
        "[string] built-in tools available at all, e.g. [\"Read\",\"Grep\",\"Glob\"]; [] for none",
      "allowed_tools" =>
        "[string] tools/patterns allowed without prompting: \"Edit\", \"Bash(mix test:*)\", \"mcp__server__tool\"",
      "disallowed_tools" => "[string] tools/patterns always denied",
      "permission_mode" => "default | accept_edits | plan | auto | dont_ask | bypass_permissions",
      "dangerously_skip_permissions" => "boolean",
      "permission_prompt_tool" => "MCP tool that answers permission prompts",
      "max_turns" => "integer agentic turns per prompt",
      "max_budget_usd" => "number spend cap per prompt",
      "working_dir" => "path: the agent's cwd",
      "add_dir" => "path or [path]: extra directories",
      "mcp_config" => "path/JSON or [..]: MCP servers for the agent",
      "strict_mcp_config" => "boolean",
      "settings" => "path or JSON string",
      "setting_sources" => "e.g. \"user,project,local\"",
      "agents_json" => "JSON string of subagent definitions",
      "agent" => "run as a named subagent",
      "env" => "object of environment variables; false unsets",
      "plugin_dirs" => "[path]",
      "worktree" => "boolean or name: run in a git worktree",
      "hermetic" => "full | project",
      "bare" => "boolean",
      "safe_mode" => "boolean",
      "timeout" => "integer ms per CLI run",
      "_note" =>
        "Any other GenAgent.Backends.Claude option passes through; unknown keys are rejected."
    }
  end

  def get("codex") do
    %{
      "model" => "e.g. gpt-5-codex",
      "profile" => "codex config profile (first turn only)",
      "sandbox" => "read-only | workspace-write | danger-full-access",
      "approval_policy" => "untrusted | on-request | never",
      "full_auto" => "boolean",
      "dangerously_bypass_approvals_and_sandbox" => "boolean",
      "skip_git_repo_check" => "boolean",
      "ignore_user_config" => "boolean",
      "working_dir" => "path: the agent's cwd",
      "env" => "object",
      "timeout" => "integer ms per turn",
      "idle_timeout_ms" => "integer",
      "response_text" => "all_messages | final_message",
      "_note" =>
        "Any other GenAgent.Backends.Codex option passes through; unknown keys are rejected."
    }
  end

  def get(_other),
    do: %{
      "_note" => "No reference for this backend; options pass through to its start_session/1."
    }

  def layering do
    "Agents resolve base options <- base per-backend defaults <- persona.options <- agent.options (later wins; null unsets a key). " <>
      "\"backend\" is a top-level persona/agent field, not an option. Switching backend starts a new session. " <>
      "Runner option for any backend: \"watchdog_ms\" (per-turn deadline in ms, default 600000, or \"infinity\")."
  end
end
