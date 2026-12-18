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

Gaps the server used to work around, closed in gen_agent 0.13 (with
gen_agent_claude 0.6 and gen_agent_codex 0.9):

| Former gap | Former workaround in gen_agent_server | What replaced it |
| --- | --- | --- |
| `resume_session/2` was a callback nothing called | `Resumable` built wrapper backend modules at runtime | gen_agent's `resume: session_id` start option (the server starts agents with `GenAgent.child_spec/2` under its own supervisor). The server adds policy: `{:resume_unsupported, _}` logs a warning, starts fresh and saves the cleared id; invalid stored ids are cleared; other startup failures are surfaced. The bundled adapters defer the real resume to the first prompt; a missing conversation now arrives as `%GenAgent.Backend.Error{kind: :session_not_found}` (see below) |
| Backends didn't describe their options | `Backends.@builtin` hard-coded enum/reserved keys; `MCP.References` hand-wrote option docs; validation ran through `start_session/1` | `GenAgent.Backend.options_schema/1` drives enum conversion, reserved (`internal: true`) keys and the `options_reference` tool; `GenAgent.Backend.validate_options/2` validates. The `start_session/1` probe remains for backends without a schema or `check_options/1` (a schema alone cannot express every rule), and `atom_values`/`reserved` for custom backends without a schema |
| Usage shape differed by backend; Claude's translator dropped cache counters | `Jobs` read Claude cache tokens from the raw terminal event; `Usage` accepted legacy key aliases | Normalized usage keys (`input_tokens` inclusive of cache, `cached_input_tokens`, `cache_write_input_tokens`, ...) from every adapter; the server reads only those |
| Session id only known on a completed result | the manager persisted it from `handle_response/3` | The `:session` event delivers it mid-turn; the server agent's `c:GenAgent.handle_stream_event/2` callback hands it to the manager at once, so a watchdog kill, interrupt or restart resumes the same conversation |

Closed in gen_agent 0.14 (with gen_agent_claude 0.7 and gen_agent_codex 0.10):

| Former gap | Former workaround | What replaced it |
| --- | --- | --- |
| No normalized "resume target not found" error | The server did not match CLI messages; a missing session was a plain job error and the operator ran `agent_update reset_session: true` | `%GenAgent.Backend.Error{kind: :session_not_found}` (`raw.session_id`), and core resets the agent's backend session itself. `Backends.resume_target_missing?/1` recognises it; the server agent's `c:GenAgent.handle_error/3` callback tells the manager, which clears the persisted id when the error names exactly the stored id (current launch only, applied in mailbox order, also across `agent_update`). The job fails with a clear error and the prompt is not resubmitted. `reset_session` stays as a deliberate reset |
| Options that carry credentials were not identifiable | Admin reads redacted only `env` | `secret: true` in option descriptors: admin reads redact `env` and every secret option; runner projections hide `sensitive`, `internal` and `secret` options |

What stays in this layer is policy: when to resume, the fresh-start fallback,
launch tokens that keep a late session report from undoing a reset, migrating
stored options a schema now marks internal, repairing invalid definitions, and
which options a host exposes.

Not proposed for gen_agent: cross-agent admission limits, job records,
personas, persistence, restart-with-resume policy. These are host policy, and
they need a store or cross-agent state.

## gen_agent_server: the multi-agent host

This is the `gen_agent_app` + `gen_agent_server` from the gen_agent roadmap,
in one package with an internal boundary:

- **Runtime core** (no protocol knowledge): `Manager` (named agent
  definitions, incarnations, crash restart with session resume, store; its
  agents run under the server's own supervisor and stop with it),
  `Jobs` (invocation lifecycle, non-destructive reads, expiry, cancellation
  contract, admission limits), `Persona` (layered options, `extends`),
  `Backends` (registry, schema-driven conversion and validation), `Store`,
  `Usage`.
- **Adapters** (only call the `GenAgentServer` facade): MCP server, stdio↔HTTP
  bridge, `mix gen_agent_server.serve`, Claude Code and Codex plugins
  (`mix gen_agent_server.init`), `bin/gas`.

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
