---
name: agent-runner
description: Use the gen-agent-runner MCP tools to delegate a bounded task or an independent review to Claude Code or Codex, coordinate parallel work, follow up with a named agent, or check an existing job.
---

# Running other agents

The `agents` MCP server runs Claude Code and Codex workers. Delegate only
within the user's authorization. If you are already a delegated worker,
do the assignment yourself unless it explicitly allows further delegation.
Never use another agent to bypass a permission restriction.

## Choose a worker

Start with `persona_list` to discover the configured workers and their
backends. Use `persona_get` for details. Pick the least powerful persona
that can do the task. The bundled read-only choices are `"reader"` for
Claude Code and `"codex-reader"` for Codex. For an independent review,
choose a fresh worker and specify the exact revision or diff to inspect.
With admin access, check `options_reference` for the backend before
creating a new persona with `persona_put` if none fits.

| Need | Tool |
|---|---|
| One self-contained task | `run` with a persona and a prompt. The worker is disposed of when done. |
| Independent tasks in parallel | `run` each with `wait_seconds: 0`, then `job_wait_many` with their IDs. |
| Continue a conversation | Find a named agent with `agent_list`, then `submit` a prompt to it. |
| Create a named agent | `agent_start` once with admin access, then `submit` for each turn. |
| Check progress or stop work | `job_get` or `job_cancel` with the job ID. |

A fresh worker cannot see this conversation. Include the goal, paths,
constraints, permitted tools and expected result in its prompt. A shared
server may use a different workspace. Confirm the server-side paths before
requesting edits and keep parallel writers in separate worktrees.

## Track results

Save `job.id` from each `run` or `submit` response. Pass it as the
`job_id` argument to `job_wait`. A wait can return a queued or running
job. Wait again on the same ID to avoid duplicating work. Check
`job.status` before using `job.result.text` or any reported
`job.result.usage`. Verify the relevant changes and tests independently.
If an agent is configured for structured output, give `run` or `submit`
a contract, for example `{"output_contract":{"source":"final_message","schema":{"type":"object"}}}`
for Codex JSON. Set the source to `"structured_output"` for Claude's native
payload and specify the properties you expect in the schema.
Read validated data from `job.result.structured`. A completed job can
carry `job.result.structured_error`; check the job before deciding how
to proceed. Schema validation checks the shape of a report. Verify the
references and claims independently before acting on it.
If your MCP client accepts progress notifications, request them on a
single-job wait to receive increases in the visible event count.
For several jobs, use `job_wait_many` with the saved IDs and `mode: "any"`
to handle the first completion, or `mode: "all"` to wait for the whole set.
Check the status in each returned snapshot after a timeout.
Poll `job_events` for progress on jobs you started. Save its cursor to
resume reading. When the response reports a gap, continue from the oldest
events on the returned page. Read the final result with `job_get`.
Reading a job never consumes it. Job history survives a restart only if
the operator enabled retention. A "lost" job was unsettled at restart and
may have changed files. Inspect the checkout before resubmitting. With
intact durable history, an unknown ID was never accepted or has expired
or been evicted. If saves failed, verify the checkout even for unknown IDs.

## Shared runner access

Use the restricted runner token for shared client sessions. If a call
requires admin access, ask the operator for help. Never read or switch to
the admin token.

- `run` must name an existing persona. Omit the backend override. Runner
  access can select any configured persona, including writable ones.
- Check `options_reference` for the persona's backend before supplying
  overrides. Only schema options without sensitive, internal or secret
  flags are eligible. The server always refuses `options.env` and
  `options.watchdog_ms`. A backend without a schema allows no overrides.
- `submit`, `agent_notify` and `job_cancel` can reach only agents shared
  with runners and one-off agents created by runners. All runner clients
  share one identity and can see each other's jobs and conversations.
  Keep secrets and private prompts out of shared work.
- `persona_put`, `persona_delete`, `agent_start`, `agent_update`,
  `agent_stop` and `agent_delete` require admin access. Sensitive option
  values are redacted for runners. Jobs created by an admin expose only
  metadata to runners.

## Connection modes

The default private stdio server gives the session admin access and uses
in-memory state. For shared agents, the operator can start a persistent
server with `mix gen_agent_server.serve --http --runner-token-file PATH`
and install the plugin for Claude Code or Codex with
`mix gen_agent_server.init --connect URL --token-file PATH`. Use the
runner file path, keeping the token itself out of prompts and configs.
