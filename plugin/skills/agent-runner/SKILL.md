---
name: agent-runner
description: Delegate work to other agents through the gen-agent-runner MCP tools (run, submit, job_wait, persona_*, agent_*). Use when a task splits into independent parts that can run in parallel, needs a second opinion from another model (Codex), needs a different permission level than this session, or needs a long-lived specialist agent that keeps its own conversation.
---

# Running other agents

The `agents` MCP server runs agents you can delegate to. Each is a separate
Claude Code or Codex process with its own context, tools and permissions.

## Pick the primitive

| Need | Tool |
|---|---|
| One self-contained task, result back | `run` (throwaway agent, disposed after) |
| Several independent tasks at once | `run` each with `wait_seconds: 0`, then `job_wait` each |
| A specialist that remembers across many prompts | `agent_start` once, then `submit` |
| Check on long work without blocking | `job_get` (progress: events, tool calls, last activity) |
| Stop something | `job_cancel` |

## Personas

`persona_list` shows ready-made definitions (`reader`, `researcher`,
`planner`, `coder`, `codex-reader`, `codex-coder` by default). Choose the least
powerful persona that can do the task: read-only work → `reader`; edits →
`coder`; a second opinion from another model family → `codex-reader`.

When none fits, make one with `persona_put`. Call `options_reference` with the
backend first: options are the backend's own (Claude: `model`, `tools`,
`allowed_tools`, `permission_mode`, `max_budget_usd`, `working_dir`,
`mcp_config`, ...; Codex: `sandbox`, `approval_policy`, `model`, ...). The
server validates options before saving and returns precise errors. Inline
`options` on `run`/`agent_start` override a persona for one agent.

## Writing the prompt

A subagent has **no** access to this conversation. Its prompt must contain
everything: the goal, relevant paths, constraints, and the exact shape of the
answer you want back (e.g. "reply with a list of file:line findings"). Agents
start in the session's working directory unless `options.working_dir` says
otherwise.

## Results

Every call returns a job: `status` is `queued`, `running`, `completed`,
`failed`, `cancelled` or `interrupted`; `result.text` holds the answer and
`result.usage` the token counts. Reading a job never consumes it. Treat a
subagent's claims like any other unverified input: check what matters before
relying on it.

## Persistence

By default this session gets a private runner: agents and jobs end with the
session. To share persistent agents across sessions, run
`mix gen_agent_server.serve --http` somewhere and set `GEN_AGENT_SERVER_URL`
(and `GEN_AGENT_SERVER_TOKEN_FILE` if not the default) before starting
Claude Code; the plugin then bridges to it.
