# Changelog

## [0.7.1](https://github.com/genagent/gen_agent_server/compare/v0.7.0...v0.7.1) (2026-12-19)


### Features

* **jobs:** replay job_changes from the oldest retained transition ([#219](https://github.com/genagent/gen_agent_server/issues/219)) ([9bd6bc0](https://github.com/genagent/gen_agent_server/commit/9bd6bc0037026b105045d6ed8255d93403119d3b)), refs [#217](https://github.com/genagent/gen_agent_server/issues/217)
* **runner:** public RunnerView reads and projection, actor: :runner on get_job and await ([#212](https://github.com/genagent/gen_agent_server/issues/212)) ([5c205ec](https://github.com/genagent/gen_agent_server/commit/5c205eca7fd91e2d3e7d3c7c8abfffba0e32bef5))


### Bug Fixes

* **jobs:** decide acceptance in the job store writer and bound cancel by its deadline ([#216](https://github.com/genagent/gen_agent_server/issues/216)) ([acce041](https://github.com/genagent/gen_agent_server/commit/acce041ee0604061cbc7097f39948ac204c769a8)), refs [#209](https://github.com/genagent/gen_agent_server/issues/209)

## [0.7.0](https://github.com/genagent/gen_agent_server/compare/v0.6.0...v0.7.0) (2026-12-18)


### ⚠ BREAKING CHANGES

* **runner:** runners no longer see jobs of agents closed to them, of agents since closed or recreated, or, with the in-memory agent store, of seeded agents from before a server restart.

### Features

* **runner:** hide jobs of agents closed to runners from the runner role ([#205](https://github.com/genagent/gen_agent_server/issues/205)) ([75389bc](https://github.com/genagent/gen_agent_server/commit/75389bcb77f5aa6571f05e5a2868ed7d36bd13e9))


### Miscellaneous Chores

* release with release-please, starting at 0.7.0 ([#210](https://github.com/genagent/gen_agent_server/issues/210)) ([7874fe4](https://github.com/genagent/gen_agent_server/commit/7874fe4cc0de11a1a14e33c0dbf830f0151cfc5d))

## 0.7.0: changes before release-please

Written by hand, covering everything merged after 0.6.0 up to the switch to
release-please. release-please adds the 0.7.0 heading above this section
when it cuts the release, listing only the commits merged after the switch,
so nothing here is repeated. Until 0.7.0 is tagged, depend on this
repository by git.

A new server. Versions up to 0.6.0 were an Ensemble-based server; this
replaces it with the agent runner described in the README. Nothing is
carried over: the old code is on the `archive/ensemble-server` branch and
the `ensemble-server-final` tag.

### Breaking changes

- `GenAgent.stop(name)` with GenAgent's default supervisor no longer stops
  a server agent (it returns `{:error, :not_found}`). Use
  `GenAgentServer.stop_agent/2`, or
  `GenAgent.stop(name, GenAgentServer.Agents)` (`MyServer.Agents` for an
  instance named `MyServer`). (#200)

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
- Job labels: each job keeps a snapshot of its agent's labels from
  submission, saved with the job, returned by `job_get`, `job_list` and
  `job_changes`, with a `labels` filter on `job_list`. The filter only
  narrows jobs the caller can already see; the runner token sees and
  matches labels only if the agent had `runner_access` at submission, a
  scoped principal only on its own jobs. Older jobs carry none. (#203)
- `subscribe_job_changes`: an in-VM push form of `job_changes`. The snapshot
  and cursor are taken with the subscription, then each change arrives as a
  message. (#199)
- Job outcomes kept across restarts with a job store; work in flight at a
  restart is marked `lost`.
- Job acceptance and settlement are acknowledged, synced writes: `submit`
  and `run` return only once the job is on disk (a failed write refuses it
  with `job_store_unavailable`), and waiters hear of an outcome only after
  its write (which, if it fails, does not withhold the outcome). `JobStore` gains the optional `put_durable/2`. (#204)
- The job scheduler no longer waits on the job store: acceptance and
  settlement writes are handed to the writer, and each caller is answered
  when its write is acknowledged or refused at its own deadline
  (`:job_store_timeout_ms`, 10 s, measured from the request). With a stalled
  store, a submit no longer queues behind other writes past the 15 s call
  timeout (an exit instead of `job_store_unavailable`, and a late
  acceptance that could leave a `run` job on an agent already disposed of).
  A pending child holds its delegation slot until refused. (#206)
- Delegation lineage: `parent_job` on `submit` and `run` records
  `parent_job`, `root_job` and `depth`, with optional depth and fan-out
  limits (`max_delegation_depth`, `max_delegation_children`, or
  `"delegation"` in the serve config). (#197)

### Agents

- Labels on agents (at most 32, bounded keys and values), set on start and
  update without a restart, with a `labels` filter on `agent_list`. (#196)
- `labels` on `run` (MCP and Elixir), validated as on `agent_start`. Run
  agents' labels are returned and filterable while the agent exists; a
  scoped principal's label selector never matches a run agent. (#202)
- `agent_message` delivered live to running agents that support it, and to
  running Claude agents through provider hooks (experimental).
- Turns are refused before dispatch when the agent's working directory is
  missing.
- Agents run under the server's own supervisor (`<name>.Agents`, with
  prompt tasks under `<name>.AgentTasks`) and stop with the server. An
  in-VM restart relaunches them from their saved sessions instead of
  quarantining them as `already_started`; a crashed manager is replaced by
  one that stops the old agents and relaunches them. (#200)

### Access

- Scoped principals: runner tokens limited to named agents, a label
  selector, their own `run` agents and listed personas, configured with
  `--principals-file`. A principal bound to a session agent has its calls
  made children of that agent's running job, so the delegation limits
  apply. (#198, part of #153)

### Tasks (experimental)

- Durable task records with MCP tools and events, behind `--task-state`.

### Development

- credo (`mix credo --strict`) and Dialyzer (`mix dialyzer`) run clean;
  `.credo.exs` is committed. (#207)
- `mix quality` and `mix quality.types` gates, CI split into test, types
  and docs jobs with SHA-pinned actions, actionlint and zizmor, dependabot,
  `AGENTS.md`, and the long README sections moved into `guides/`. (#208)
