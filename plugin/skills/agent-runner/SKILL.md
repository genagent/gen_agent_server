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

When none fits, make one with `persona_put` (admin access only; see below).
Call `options_reference` with the
backend first: options are the backend's own (Claude: `model`, `tools`,
`allowed_tools`, `permission_mode`, `max_budget_usd`, `working_dir`,
`mcp_config`, ...; Codex: `sandbox`, `approval_policy`, `model`, ...). The
server validates options before saving and returns precise errors. Inline
`options` on `run`/`agent_start` override a persona for one agent.

## Writing the prompt

A subagent has **no** access to this conversation. Its prompt must contain
everything: the goal, relevant paths, constraints, and the exact shape of the
answer you want back (e.g. "reply with a list of file:line findings"). An
agent's working directory comes from its options (`working_dir`) or, failing
that, the server's base directory. With the default private runner that is
this session's directory. On a shared server it is wherever the server or the
persona says, not necessarily yours, so name absolute paths in the prompt.

## Results

Every call returns a job: `status` is `queued`, `running`, `completed`,
`failed`, `cancelled` or `interrupted`; `result.text` holds the answer and
`result.usage` the token counts. Reading a job never consumes it. Treat a
subagent's claims like any other unverified input: check what matters before
relying on it.

## Runner access

A shared server can give sessions a restricted runner token instead of the
admin token. Any admin-only call then fails with "requires the admin token;
this client has runner access". Don't retry it: work within these limits, or
ask the user.

- `run` must name an existing persona and leave out `backend`, even one that
  matches the persona's. Overrides are limited to options that
  `options_reference` lists for that backend without the `sensitive` or
  `secret` flag, other than `watchdog_ms`: for example `model`, `effort`,
  `max_turns` or `max_budget_usd`. A backend with no option reference accepts
  no overrides. Tools, permissions, sandbox, working directory and `env` come
  from the persona or the server.
- `submit`, `agent_notify` and `job_cancel` work only on agents the operator
  opened to runners, plus agents that runner clients created with `run`.
  `agent_list` shows only those agents. All runner clients count as one: other
  sessions with the runner token can see, use and cancel the same agents and
  jobs, so don't put anything in a prompt that they shouldn't see.
- `persona_put`, `persona_delete`, `agent_start`, `agent_update`,
  `agent_stop` and `agent_delete` are admin only. For a new persona or a
  long-lived agent, ask the user.
- Reads show `"[redacted]"` for security-relevant and secret option values.
  Job errors are short codes (`backend_error`, `timeout`, `not_permitted`,
  ...), not backend messages.
- Jobs an admin created show only metadata (status, timestamps, usage), never
  their prompt, result or error, even on an agent you can reach.

## Persistence

By default this session gets a private runner: agents and jobs end with the
session. To share persistent agents across sessions, run
`mix gen_agent_server.serve --http` somewhere and set `GEN_AGENT_SERVER_URL`
(and `GEN_AGENT_SERVER_TOKEN_FILE` if not the default) before starting
Claude Code; the plugin then bridges to it. For runner access, start the
server with `--runner-token-file PATH` and point `GEN_AGENT_SERVER_TOKEN_FILE`
at that file.
