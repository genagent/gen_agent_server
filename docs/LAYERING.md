# Layering: gen_agent, gen_agent_server, the user

The test for each piece: **does every agent need it (gen_agent), does every
multi-agent host need it (gen_agent_server), or does it encode one team's
choices (the user)?** When unsure, keep it out of gen_agent. Move it down only
once a second consumer needs it, or once the server is working around a gap.

## gen_agent: one agent, done completely

Already there: the gen_statem lifecycle, FIFO request queue, ask/tell/poll,
exact-ref cancel and interrupt, completion recipients and streaming,
notifications and halt/resume, hooks (prompt rewrite, skip, usage accounting,
token budget halt), turn/state/mailbox telemetry, supervision and registry,
and backends with normalized events.

Gaps the server works around today (candidates to move down):

| Gap | Workaround in gen_agent_server | Proposed gen_agent change |
| --- | --- | --- |
| `resume_session/2` is a callback nothing calls | `Resumable` builds wrapper backend modules at runtime | `start_agent(..., resume: session_id)` calls `resume_session/2` |
| Backends don't describe their options | `Backends.@builtin` hard-codes enum/reserved keys per backend; `MCP.References` hand-writes option docs; validation runs through `start_session/1` | optional `options_schema/0` callback (types, enums, reserved, docs) |
| Usage shape differs by backend; Claude's translator drops cache counters | `Jobs` reads Claude cache tokens from the raw terminal event | documented normalized usage keys, filled in by every translator |

Not proposed for gen_agent: cross-agent admission limits, job records,
personas, persistence, restart-with-resume policy. These are host policy, and
they need a store or cross-agent state.

## gen_agent_server: the multi-agent host

This is the `gen_agent_app` + `gen_agent_server` from the gen_agent roadmap,
in one package with an internal boundary:

- **Runtime core** (no protocol knowledge): `Manager` (named agent
  definitions, incarnations, crash restart with session resume, store),
  `Jobs` (invocation lifecycle, non-destructive reads, expiry, cancellation
  contract, admission limits), `Persona` (layered options, `extends`),
  `Backends` (registry and validation), `Store`, `Usage`.
- **Adapters** (only call the `GenAgentServer` facade): MCP server, stdio↔HTTP
  bridge, `mix gen_agent_server.serve`, Claude Code plugin, `bin/gas`.

The multi-agent control this layer should offer, and stop at: named agents,
a job per invocation with limits and fair ordering, delegation (`run`) with
lineage and depth limits, usage accounting, and durability.

## The user: content and policy

Persona contents (models, tools, permissions, prompts, budgets), which
backends are registered, limit values, the store, and workflows built from
the primitives (implement/review loops, worktree isolation, which personas
may delegate). `priv/default_config.json` is an example, not policy. The
`codex-*` danger-full-access personas exist only for this machine.

## Placement of planned work

| Work | Layer |
| --- | --- |
| Job durability (persist records, in-flight become `lost`) | server core |
| Job lineage (`parent_job`, `root_job`) | server core |
| Delegation depth/fan-out limits | server core (mechanism); which personas may delegate is the user's |
| Progress notifications for `run`/`job_wait` | MCP adapter (data already in job progress) |
| Review loops, worktrees | user (could ship as plugin skills, not code) |
