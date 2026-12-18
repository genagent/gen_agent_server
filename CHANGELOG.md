# Changelog

## 0.7.0 (unreleased)

A new server. Versions up to 0.6.0 were an Ensemble-based server; 0.7.0
replaces it with the agent runner described in the README. Nothing is
carried over: the old code is on the `archive/ensemble-server` branch and
the `ensemble-server-final` tag.

### Runner

- Personas, persistent named agents (resumed from saved sessions after a
  crash or restart), jobs with an explicit lifecycle, and `run/2` for
  throwaway subagents. Any gen_agent backend; Claude and Codex adapters are
  optional dependencies. Built on gen_agent 0.15.
- MCP interface over stdio and HTTP (optional `snodo` dependency), with
  `mix gen_agent_server.serve`, the `bin/gas` client and a runner plugin for
  Claude Code and Codex.
- Admin and runner token tiers. The server checks Host and Origin, scrubs
  agent environments of credentials, and keeps backend text out of runner
  errors.

### Jobs

- Compact, role-aware job reads (`view: summary`) in Elixir and MCP, and
  `gas watch` for following known jobs.
- A bounded, scoped `monitor` of active jobs and scheduler capacity, with its
  result schema published as a versioned MCP resource.
- `job_changes`: page through job lifecycle changes from an atomic snapshot.
- `subscribe_job_changes`: an in-VM push form of `job_changes`. The snapshot
  and cursor are taken with the subscription, then each change arrives as a
  message. (#199)
- Job outcomes kept across restarts with a job store; work in flight at a
  restart is marked `lost`.
- Delegation lineage: `parent_job` on `submit` and `run` records
  `parent_job`, `root_job` and `depth`, with optional depth and fan-out
  limits (`max_delegation_depth`, `max_delegation_children`, or
  `"delegation"` in the serve config). (#197)

### Agents

- Labels on agents (at most 32, bounded keys and values), set on start and
  update without a restart, with a `labels` filter on `agent_list`. (#196)
- `agent_message` delivered live to running agents that support it, and to
  running Claude agents through provider hooks (experimental).
- Turns are refused before dispatch when the agent's working directory is
  missing.

### Access

- Scoped principals: runner tokens limited to named agents, a label
  selector, their own `run` agents and listed personas, configured with
  `--principals-file`. A principal bound to a session agent has its calls
  made children of that agent's running job, so the delegation limits
  apply. (#198, part of #153)

### Tasks (experimental)

- Durable task records with MCP tools and events, behind `--task-state`.
