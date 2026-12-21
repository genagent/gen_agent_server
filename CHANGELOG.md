# Changelog

## [0.8.0](https://github.com/genagent/gen_agent_server/compare/v0.7.1...v0.8.0) (2026-12-21)


### ⚠ BREAKING CHANGES

* **tasks:** runner and scoped callers of task_update must pass the task's report_key, which the worker reads in its first prompt. Runner and scoped submit, agent_notify and agent_message to task agents are refused (unknown_agent); admins steer task agents with task_message. In the Elixir API, every function taking scope: raises ArgumentError for a value that is not a GenAgentServer.Scope, and functions that do not apply a scope (message/3, hook_event/3, monitor/1, usage/1, job_changes/1, subscribe_job_changes/1, the task functions other than task_update/2, and admin writes) return {:error, {:scope_unsupported, name}} instead of running as admin.

### Features

* **bench:** agent bank bake-off, headless CLI vs TUI ([#221](https://github.com/genagent/gen_agent_server/issues/221)) ([3230b87](https://github.com/genagent/gen_agent_server/commit/3230b87655a961cbf5db4928adab459a01aebe45))
* **jobs:** expose bounded event journals ([e9968b2](https://github.com/genagent/gen_agent_server/commit/e9968b2ab1cc038bb413f910d12b8e3a975c271d))
* **jobs:** wait for any or all jobs in a set ([389d6d6](https://github.com/genagent/gen_agent_server/commit/389d6d6d6ba52264edd244a1c111dc4052b93a38))
* **mcp:** report progress during job waits ([d662063](https://github.com/genagent/gen_agent_server/commit/d6620636e93914f3b9ed08dbaadcf54da909c093))
* **mcp:** select listener tools at startup ([6f0206f](https://github.com/genagent/gen_agent_server/commit/6f0206fe28ef979cb2b651c1d7183f3e628fa1e6))
* **tasks:** a per-task report key for task_update ([#232](https://github.com/genagent/gen_agent_server/issues/232)) ([c7f322e](https://github.com/genagent/gen_agent_server/commit/c7f322e0089fb71df4797a6865a5d60b9cc2ae23))
* **tasks:** accept labels on task_start for the task agent and its jobs ([#225](https://github.com/genagent/gen_agent_server/issues/225)) ([be5955e](https://github.com/genagent/gen_agent_server/commit/be5955e2c1e17e6d823a03bda1da89b84a60fc9f))
* **tasks:** configurable name for the worker's report tool ([#227](https://github.com/genagent/gen_agent_server/issues/227)) ([33651b9](https://github.com/genagent/gen_agent_server/commit/33651b9bffb69a85810e20e6e53b33f1dff25560))
* **tasks:** task_message takes an expected_question ([#240](https://github.com/genagent/gen_agent_server/issues/240)) ([7275b8d](https://github.com/genagent/gen_agent_server/commit/7275b8d3b8206eea5bb9f4d7df58e9e0a4a1ee75))


### Bug Fixes

* **ci:** key Dialyzer cache by installed toolchain ([06fa016](https://github.com/genagent/gen_agent_server/commit/06fa016c16620a00ade41a258c71ac927f9e4349))
* **jobs:** publish durable admission success before dispatch ([82e15ad](https://github.com/genagent/gen_agent_server/commit/82e15ad4d62280399861951ae211990f29c057c9))
* **jobs:** release waiters when observation ends ([9bc1f32](https://github.com/genagent/gen_agent_server/commit/9bc1f32050ce4013120238fc472b8114d8eacae2))
* **jobs:** retire claims after abandoned writer handoff ([8a133dd](https://github.com/genagent/gen_agent_server/commit/8a133dd644ad935254f5c7cddd34834854c7dbfb))
* **jobs:** sync the delete of a refused acceptance record ([#233](https://github.com/genagent/gen_agent_server/issues/233)) ([13a823c](https://github.com/genagent/gen_agent_server/commit/13a823c386e056b73a1395874d50736ec520de9d))
* **jobs:** use the job timestamp clock for expiry ([8188658](https://github.com/genagent/gen_agent_server/commit/8188658984de7499e7736b3a634d448e339af743))
* **mcp:** keep the bridge usable in minimal installs ([04b32ee](https://github.com/genagent/gen_agent_server/commit/04b32ee157ca9ac5bbf49c0a53319fea5e839ebf))
* **tasks:** hold queued jobs while saving a stop or close ([6be3cb5](https://github.com/genagent/gen_agent_server/commit/6be3cb595631807ddcfbe82272609545ac47a7b5))
* **tasks:** let scoped workers report on tasks their scope reaches ([#229](https://github.com/genagent/gen_agent_server/issues/229)) ([d859352](https://github.com/genagent/gen_agent_server/commit/d859352d8d5d1822a3e2baa3fc568b86dc03eb86))
* **tasks:** no Manager timing signal for a bound task_update ([#235](https://github.com/genagent/gen_agent_server/issues/235)) ([85cd19d](https://github.com/genagent/gen_agent_server/commit/85cd19df0175056dc3fd1717ee997c2ad55b269a))
* **tasks:** read an update's Manager lookups in the caller ([cd4c3dc](https://github.com/genagent/gen_agent_server/commit/cd4c3dcec0f8b06d51b49148e5542c710eac7c77))
* **tasks:** recover accepted report-key retries ([6899ce2](https://github.com/genagent/gen_agent_server/commit/6899ce2c85a46d62624deab154733e1f6a73f9b2))
* **tasks:** redact report keys embedded in job replies ([f4fb15b](https://github.com/genagent/gen_agent_server/commit/f4fb15bb765fab3066909ef2c0370c84d01057de))


### Performance Improvements

* **tasks:** bound UTF-8 cleanup for stored reports ([e470b22](https://github.com/genagent/gen_agent_server/commit/e470b22eec865445fb8a13a8be75cad9d6f3d42a))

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
