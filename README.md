# GenAgentServer

A general agent runner on [GenAgent](https://github.com/genagent/gen_agent).
Use it as a library inside an Elixir application, run it standalone as an
MCP server, or install the [Claude Code and Codex plugins](#claude-code-and-codex-plugins)
to delegate work and reviews from either client.

- **Personas**: named agent definitions. Each is a backend (`claude`, `codex`,
  or one you register) plus that backend's own options: model, tools,
  permission mode, sandbox, working directory, MCP servers, budget, and so on.
- **Agents**: long-lived and named. Each is built from a persona plus
  overrides, persisted with its backend session id, resumed after a crash or
  a restart, and updatable in place without losing its conversation.
- **Jobs**: every prompt is a job with a string id and an explicit lifecycle
  (`queued → running → completed | failed | cancelled | interrupted | lost`). Reads
  never consume a result. You can wait on a job with a timeout or cancel it,
  and finished jobs expire.
- **`run`**: the subagent primitive. It starts a throwaway agent from a
  persona, gives it one task, and disposes of it when the job finishes.

## Library

```elixir
# mix.exs
{:gen_agent_server, github: "genagent/gen_agent_server"},
{:gen_agent_claude, "~> 0.9.0"},   # whichever backends you use
{:gen_agent_codex, "~> 0.11.1"}

# supervision tree
{GenAgentServer,
 store: {GenAgentServer.Store.File, path: "priv/agents.json"},
 base: %{"backend" => "claude",
         "options" => %{"working_dir" => "/srv/repo"},
         "backends" => %{"claude" => %{"model" => "haiku"}}},
 personas: %{"reader" => %{"options" => %{"tools" => ["Read", "Grep", "Glob"]}}}}
```

```elixir
{:ok, _} = GenAgentServer.put_persona("reviewer", %{
  "backend" => "claude",
  "options" => %{"model" => "sonnet", "tools" => ["Read", "Grep"], "permission_mode" => "plan"}})

{:ok, "rev"} = GenAgentServer.start_agent("rev", persona: "reviewer")
{:ok, job} = GenAgentServer.ask("rev", "Review lib/foo.ex")         # submit + await
job["result"]["text"]

{:ok, id} = GenAgentServer.run("Find dead code in lib/", persona: "reader")   # subagent
{:ok, job} = GenAgentServer.await(id, 120_000)
GenAgentServer.cancel(id)

GenAgentServer.update_agent("rev", %{"options" => %{"model" => "opus"}})      # keeps the conversation
```

### Agent processes and restarts

Agents run under the server's own supervisor (`<name>.Agents`, with their
prompt tasks under `<name>.AgentTasks`), not under GenAgent's global one. They
stop when the server stops. Restarting a `GenAgentServer` inside the same VM
relaunches the agents its store holds (seeds, and agents saved by a file
store) from their saved sessions. If the server's manager crashes, or the
`Usage` or `Hooks` process before it (the tree is `rest_for_one`), the new
manager stops the old agents together and relaunches them the same way.

Not relaunched: agents created at runtime with the default memory store, and
`run` agents. Turns running at the stop end there; their jobs are recorded
as `lost` with a job store, and are gone without one.

`GenAgent.stop(name)` with GenAgent's default supervisor returns
`{:error, :not_found}` for these agents. Use `GenAgentServer.stop_agent/2`,
or name the supervisor: `GenAgent.stop(name, GenAgentServer.Agents)` (or
`MyServer.Agents` for an instance started with `name: MyServer`). Stopped that
way, the agent stays defined but not running until it is updated or the
server restarts. A name already held by an agent this server does not own
(one started with `GenAgent.start_agent/2`, or another `GenAgentServer`
instance's agent) quarantines this server's agent of that name as
`already_started`.

### Option layers

```
base.options  <-  base.backends[backend]  <-  persona.options  <-  agent.options
```

Later layers win. A `null` value unsets a key set by an earlier layer. Options
are the backend's own option names. They pass straight through and are
validated against the backend's option schema (see "Backends and resume")
before anything is saved, so
every option the backend supports is available, and unknown keys or bad
values come back as precise errors. Keys the runner manages itself (for
example `resume`) are reserved. Switching an agent's backend starts a new
session.

Persona and agent reads redact the values of `env` and of every option the
backend marks `secret: true` (values that can carry credentials, such as
Claude's `extra_args`, `mcp_config`, `settings`, `agents_json`, `plugin_urls`
and `runner_options`, or Codex's `config_overrides`). Other options stay
visible, including those gen_agent marks `sensitive`: that flag means
security-relevant (permissions, sandbox, working directory), which an
operator needs to see, not secret. Options are classified with the schema of
the backend the agent actually runs (a persona's current backend for persona
reads), and a key that schema does not describe is redacted like a secret.
Stored values are never redacted. Reads redact every option value for an
unknown backend or a backend without a schema. Redaction applies to
top-level option keys only; nested values under visible options are returned
as stored.

Writing a read back is safe where a stored value exists in the same layer:
passing `"[redacted]"` to `persona_put` or `agent_update` keeps that option's
stored value. Where there is none (a new persona, `agent_start`, `run`), a
`"[redacted]"` value is rejected as an invalid option naming the key, before
anything is launched or saved.

A persona can set `"extends"` to another persona's name. The chain (at most 8)
merges root-first into the `persona.options` layer, and `"backend"` and
`"description"` are inherited unless the child sets them. A persona that others
extend cannot be deleted, and a change that would make one of them invalid is
rejected. A session is only resumed on the backend that issued it, so an agent
whose persona chain changes backend starts fresh at its next launch.

### Backends and resume

The `claude` and `codex` backends are registered when their packages are
installed. Add your own with `backends: %{"name" => %{module: Mod}}`.

Each backend describes its options with `GenAgent.Backend.options_schema/1`.
The runner builds everything from that schema: string values for enum and
atom options (for example `permission_mode`, `sandbox`) become atoms, options
marked `internal: true` (for example `resume`, `session_id`) are reserved,
the `options_reference` MCP tool lists the rest with types, values and docs,
and options are checked with `GenAgent.Backend.validate_options/2` before
anything is saved or started. A backend that has only a schema (no
`check_options/1`) is also probed with `start_session/1`, since a schema
cannot express every rule. A custom backend without a schema keeps the old
hand-written form, `%{module: Mod, atom_values: ["key"], reserved: ["key"]}`,
and is validated by its `start_session/1`.

Options saved by an earlier version that a schema now marks `internal: true`
(for example Codex `verbose`) are dropped when the state loads, with a
warning naming the agent or persona and the key.

#### Working directories

Before each turn the agent checks the `working_dir` it launched with (or its
legacy alias `cwd`). If the directory has disappeared or is now a file, the
job fails with `cwd_missing` before the provider runs. Restore the directory
and submit a new turn to continue the same session.

`agent_get` and `agent_list` report `cwd_exists` as true, false, or null when
no directory was configured or its state is unknown. Runners see the flag
only for agents they can access. The check adds no path to the error.
A directory can still change after the check.

#### Resume

Agents start under the server's supervisor with gen_agent's `resume:`
option (`GenAgent.child_spec/2`). The
session id is stored as soon as the backend reports it, mid-turn, so a
watchdog kill, interrupt or restart continues the same conversation. Each
launch of an agent has its own token, and a session report from an earlier
launch (after a reset, update, stop or recreate) is ignored. The latest
report from a running agent is committed before an update or crash restart.

What is and is not recovered:

- After a crash of the server's manager, a session report the agent sent to
  the old manager after its last commit is lost: the relaunch resumes the
  last saved id (or starts fresh if none was saved).

- A backend without `resume_session/2` (`{:resume_unsupported, _}`) starts
  fresh. The warning is logged and the cleared session id is saved.
- Invalid stored ids (empty, or not a string) are cleared with a warning.
- Any other startup failure from the resume (options, credentials,
  executable) is surfaced, not masked: the agent is reported as `invalid`.
- The bundled Claude and Codex adapters accept any id at startup and only
  discover a missing conversation on the first prompt. That turn fails with
  gen_agent's `%GenAgent.Backend.Error{kind: :session_not_found}`, and core
  resets the agent's backend session itself. When the error names a nonempty
  `raw.session_id` equal to the id stored for the agent's current launch, the
  server clears that persisted id as soon as it processes the report, so a
  restart does not retry the dead id. Session and missing-session reports are
  applied in mailbox order, also across an `agent_update`, which drains them
  again after stopping the old agent and resumes from what is stored then.
  The job fails with "the stored session no longer exists; the next turn
  starts a fresh session" (code `session_not_found`). Any other error, such as
  the legacy `{:session_not_found, id}` tuple, stays an ordinary job error and
  clears nothing. The prompt is not resubmitted: submit it again if you want
  it run. `agent_update {"reset_session": true}` remains for discarding a
  healthy conversation on purpose. At startup only, the legacy tuple naming
  the id being resumed also falls back to a fresh session, like the
  normalized error.

#### Repairing an invalid agent

An agent whose saved definition no longer validates (unknown or reserved
option, removed backend, a persona that broke) is listed with status
`invalid` and is never discarded or overwritten. Fix it in place with
`agent_update` (`options`, `replace_options`, `persona`, `backend`): on
success the agent is validated, started and moved back to the active agents.
If you fixed its persona instead, an empty `agent_update` reactivates it.
A failed repair leaves it invalid and unchanged. `agent_stop` removes it.

### Labels

An agent can carry labels: a small map of string keys and string values that
the server stores with its definition, persists, and returns in `agent_get`
and `agent_list`. The server gives them no meaning. A host uses them to tag
agents with whatever it tracks (for example `{"team": "infra"}`), and to find
them again with a filter.

```elixir
{:ok, _} = GenAgentServer.start_agent("rev", persona: "reviewer", labels: %{"team" => "infra"})
GenAgentServer.list_agents(labels: %{"team" => "infra"})             # exact match on every pair
GenAgentServer.update_agent("rev", %{"labels" => %{"team" => nil, "tier" => "2"}})
```

- Set them with `labels` on `agent_start` or `agent_update` (admin only; see
  `run` below for the one exception). On
  `agent_update` they are merged into the stored labels, and a key set to
  `null` is removed.
- An `agent_update` that changes only `labels` does not restart the agent,
  keeps its revision (queued runner jobs stay valid), and works while the
  agent is busy. Combined with other changes, labels apply with the restart,
  and a failed update leaves them unchanged.
- `agent_list` takes a `labels` filter and returns only agents that carry
  every given pair with exactly that value. An empty filter matches all.
- Limits: at most 32 labels per agent. A key is 1 to 63 characters of
  `A-Z a-z 0-9 . _ : / -`, starting with a letter or digit. A value is a string
  of at most 256 bytes without control characters. Invalid labels are refused
  with an error that names the key and never echoes the value.
- A seed or stored definition with invalid labels is quarantined like any
  other invalid definition and shows `labels: {}`. It cannot be reactivated
  until its labels are fixed: a labels-only `agent_update` (for example
  removing the bad key) fixes them and keeps it quarantined (its `reason`
  stays until reactivation); an empty `agent_update` then reactivates it.
- Labels are not secret: runners see them on the agents they can reach, and
  can filter by them. They cannot set them on existing agents, only on their
  own `run` agents.
- `run` takes `labels` too (MCP and `GenAgentServer.run/2`), for runners and
  scoped principals as well as admins, with the same validation. The
  throwaway agent returns them in `agent_get` and `agent_list` and matches
  the `labels` filter while it exists. Its labels were chosen by whoever ran
  it, not by an admin: such agents show `ephemeral: true`, and a host that
  routes work by label should check that before trusting the labels of a
  match. A scoped principal's `agent_labels` selector never matches a run
  agent, so its labels cannot hand it to another principal.

Jobs carry labels too:

- Each job records `labels`: a snapshot of its agent's labels taken when the
  job was submitted. It does not follow later label changes, and it stays
  after the agent is gone, so a run agent's jobs keep their labels once the
  agent is disposed. Job labels are saved with the job by a job store.
- `job_list` (and `GenAgentServer.list_jobs/1`, in both views) takes a
  `labels` filter with the same rules as `agent_list`: only jobs carrying
  every given pair with exactly that value. An invalid filter is refused.
- `job_get` and `job_list` return the labels; `job_changes` entries and
  `subscribe_job_changes` messages carry them too (the snapshot those return
  on first call or resync does not: read a job to learn its labels). The
  `view: "summary"` projection does not include them, but the filter works
  with it.
- The filter only narrows the jobs the caller can already see. The plain
  runner token sees a job's labels, and matches them, only if its agent had
  `runner_access` when the job was submitted. A scoped principal sees and
  matches them only on its own jobs: a snapshot can predate its reach (an
  agent relabeled into its selector, its session agent's jobs). Otherwise
  the labels are left out of their responses. This projection is applied to
  MCP responses; in-VM `get_job/2` and `list_jobs/1` return jobs as stored
  (only label matching follows the rule), so a host that projects jobs for
  runners itself checks `GenAgentServer.job_labels_visible?/2`.
- Jobs recorded before job labels existed carry `labels: {}` for admins (no
  `labels` key for runners) and match only an empty filter.

### Stores

`GenAgentServer.Store.File` (JSON file, atomic writes, mode 0600) and
`GenAgentServer.Store.Memory`. Implement `GenAgentServer.Store` to use
anything else. If a persona or agent mutation succeeds in memory but
the save fails, the Elixir API returns `{:ok, result, [persisted: false, warning: message]}`.
MCP returns the successful result with a `"warning"` field.

### Retaining job outcomes

Jobs live in memory by default, even with HTTP or `--state`. To retain them
across restarts, give one server its own private log, separate from agent state.

```sh
mix gen_agent_server.serve --http --job-state ~/.local/share/gen_agent_server/jobs.jsonl
```

Alternatively set `GEN_AGENT_SERVER_JOB_STATE` or pass
`job_store: {GenAgentServer.JobStore.File, path: path}` to `start_link/1`.
The default is `GenAgentServer.JobStore.Memory`. Implement
`GenAgentServer.JobStore` to use another store.

After a restart, use `job_get` or `job_wait` with the original ID. **Lost**
means the server or job scheduler restarted while the job was queued or
running. With intact history written by this version, a lost job without
`started_at` never ran. A timestamp means the scheduler dispatched the
request, which may still have been waiting inside the agent. It may or
may not have changed files. Inspect the checkout before resubmitting.
During VM shutdown only completed settlements are saved, since stopping
agents can produce failures for unfinished work.

Acceptance and settlement are acknowledged writes. A `submit` or `run`
returns only after the acceptance record is written and synced to disk; if
that write fails or the store does not answer within `:job_store_timeout_ms`
(10 s by default, at most 12 s, measured from each caller's request), the
job is refused with `job_store_unavailable` and never runs (a `run` disposes
of its agent, and the refused record is deleted in case the write landed
late). A settled outcome is written and synced before anyone hears of it:
waiters (`await`, `job_wait`), cancellers, the change feed, and readers of
the job, who see it as it was until then. If that write fails the outcome is
still delivered, and the failure shows in the admin monitor's `job_store`
health; if the store does not answer within the same timeout the outcome is
delivered anyway. The job scheduler hands these writes to the job store's
writer and does not wait for them, so a stalled store holds up only the
callers whose writes are out, never the scheduler. A job whose acceptance
write is out counts toward `:max_pending` and holds its delegation slot. A
settled job frees its global and backend slots at once, but its agent takes
the next job only once the outcome is announced. If the scheduler crashes
with acceptance writes out, those records are deleted as it stops; if it is
killed, they come back as `lost` after the restart. The running record and
deletions stay queued writes. With the file store this costs about one
fsync per write: on a local SSD under macOS, a `submit` went from about
0.1 ms to 1.1 ms and an `ask` from about 0.05 ms to 1.4 to 2 ms (fake
backend, 300 sequential calls). The writer does these writes in turn, so
acceptance throughput is bounded by the disk's fsync rate, and settling
many jobs at once (an agent removed with a long queue, runner access
revoked) costs one fsync per job. An acknowledged write also waits behind
a log compaction, which rewrites and syncs the whole log about every
`live / 3` writes. The in-memory
default writes nothing. A custom `JobStore` can implement the optional
`put_durable/2`; otherwise `put/2` is used for these writes too.

The server never replays the prompt. It tries to interrupt
surviving turns on persistent agents and disposes of orphaned one-off
agents. Lost jobs have no usage or cost. Recovery never adds to usage totals.

The mode 0600 JSON lines log stores the admin job view at acceptance,
dispatch and settlement.
The log includes ID, agent, persona, backend, ephemeral flag, label,
status, timestamps, prompt preview (up to 200 bytes plus an ellipsis),
progress summary, result including session ID, public error and error info,
usage and cost. Private metadata is limited to creator role, runner error
code, agent incarnation, revision and ephemeral ownership. The agent store
also retains the incarnation so runner monitor counts follow a restored
definition. Runner redaction still applies. No separate full prompt, event
stream, PID, reference or monitor is saved. **Protect the file** since short
prompts fit in the preview and results can quote inputs or contain secrets.

Sweeps remove terminal jobs after `job_ttl_ms` (one hour by default) and
evict the oldest outcomes over `max_jobs` (1,000 by default). The server
compacts the log on load and at a sweep with more than twice as many lines
as live records. A truncated final write is recoverable. A corrupt interior
line or other load failure stops startup.

With intact durable history, an unknown ID was never accepted or has
expired or been evicted. Writes run asynchronously so storage failures
do not block jobs. A failed write or a crash before a write reaches disk
can leave history missing or stale. In that case neither an unknown ID
nor a missing start time rules out execution. Admin `monitor` reports
`job_store.kind`, `ok`, `failures`, `last_error_at` and `queue`. The queue
is the current writer mailbox length. It can grow even while `ok` is true.
A successful write restores `ok` without repairing earlier gaps. Each
streak of failures logs one warning.

Recovery waits for earlier writes and the load to finish without a timeout.
During an orderly shutdown under an application supervision tree, the
writer has up to 30 seconds to drain its queue. `mix gen_agent_server.serve`
starts the server outside that tree, so stopping the VM can drop queued
writes and leave the same gaps in history.

### Delegation lineage

A job created from inside another job can say so: pass `parent_job` (the id
of the running job making the call) to `submit` or `run`. The new job then
records `parent_job`, `root_job` (the first job of the chain) and `depth` (1
for a direct child), and job reads return them (`job_get`, `job_wait`,
`job_list`; not the `view: "summary"` projection, which has a fixed field list). Top-level jobs have
`parent_job: null`, `root_job: null`, `depth: 0`. Lineage is persisted with
the job when a job store is configured.

```elixir
{:ok, child} = GenAgentServer.run("Check the tests", persona: "reader", parent_job: parent_id)
```

- The parent must be `running` (delegation happens inside a turn). A parent
  that is unknown, finished or queued is refused; the error message ends in
  `(invalid_parent_job)`.
- A runner may name only a parent running on an agent it can reach (the
  same rule as `job_cancel`). Any other parent is refused like an unknown
  one. Runners see lineage on the jobs they get full details for (jobs a
  runner created); the metadata-only view of admin-created jobs is unchanged
  and leaves it out. A link to a job runners cannot see (a task's job) reads
  as `null` for runners.
- Limits, off unless configured: `max_delegation_depth` (how deep a chain
  may go; `0` turns delegation off) and `max_delegation_children` (how many
  jobs one job may delegate, counted while the server runs). Library options
  of `GenAgentServer`, or `"delegation": {"max_depth": N, "max_children": N}`
  in the `serve --config` file. Values must be non-negative integers; other
  values, and unknown keys under `delegation`, are refused at start. A refused
  attempt's message ends in `(delegation_limit)` and the attempt does not
  count. `run` checks `parent_job` and the limits before it starts its
  throwaway agent.
- The server does not know which job an MCP call comes from, so `parent_job`
  is stated by the caller. The delegation limits bind only callers that
  state it; a caller that leaves it out creates a top-level job. How an agent
  learns its own job id (for example from its prompt) is up to the host.
  Scoped principals (#153, planned) close this gap by letting the server
  know a scoped caller's job, so the limits cannot be skipped by leaving
  `parent_job` out.

### Usage and telemetry

`GenAgentServer.usage()` returns in-memory totals under `"agents"`, `"personas"`,
`"backends"`, and `"total"`. Pass any combination of `agent:`, `persona:`, and
`backend:` to filter all four sections. Jobs without a persona contribute to
the other sections. Ephemeral `run` jobs contribute to persona, backend, and
overall totals. Totals are per runner instance, survive job expiry and Manager
restarts, and reset on runner restart.

Each total includes a `"jobs"` map of terminal status counts and a `"turns"`
count of settled jobs that were dispatched to their agent (a job cancelled
while still waiting for capacity counts as a job but not a turn). Turns
started by `notify` or `agent_notify` are excluded.

Token totals include `"input_tokens"`, `"output_tokens"`,
`"cached_input_tokens"`, and `"cache_write_input_tokens"`. These are the
normalized keys every gen_agent adapter reports: `"input_tokens"` includes
cache reads and writes, which are subsets of it. Resumed Claude sessions
report per-turn usage. Codex reports deltas from its last completed turn. The
first completed Codex turn after a resume can lack usage, and a later
successful job can include usage from an earlier failed or interrupted turn.

`"cost_usd"` sums reported costs and is `nil` (JSON `null`) when no matching
job reported a cost. Every terminal job exposes top-level `"usage"` and
`"cost_usd"`, with `nil` for unavailable values. Only completed jobs have a
`"result"`, which also carries usage and any reported cost.

A failed job exposes a human-readable string in `"error"`. For a provider
error, `"error_info"` also includes `"provider"`, `"kind"`, `"retryable"`, and
`"status"`. These fields are null when unavailable.

Job telemetry uses the prefix `[:gen_agent_server, :job]`. Each event carries
`:job_id`, `:agent`, `:persona`, `:backend`, `:status`, and `:ephemeral` metadata.

| Event | When | Measurements |
| --- | --- | --- |
| `:submitted` | Job accepted | `:system_time` in native units |
| `:started` | Dispatched to the agent | `:duration_ms` since submission |
| `:first_event` | First stream event received | `:duration_ms` since submission and `:dispatch_to_first_event_ms` since dispatch |
| `:finished` | Job settled | `:duration_ms` since submission, plus `:input_tokens`, `:output_tokens` and `:cost_usd` when reported |

The first event can be a session update before any text arrives. A job that
ends without a stream event emits no `:first_event`. Its `progress` fields
`first_event_at` and `last_event_at` stay null. Otherwise those fields record
the first and latest event receipt times in UTC. Use the monotonic telemetry
durations to measure elapsed time. MCP callers can read these timestamps via
`job_get` and `job_wait` when progress is visible. `job_list` keeps its brief
progress fields.

## Standalone MCP server

Requires the optional `:snodo` dependency.

```sh
mix gen_agent_server.serve                     # stdio, in-memory: one private runner per client
mix gen_agent_server.serve --http              # 127.0.0.1:4790, persistent state, bearer token
mix gen_agent_server.serve --connect URL       # stdio bridge to a running HTTP server
```

HTTP serving binds to loopback and requires a bearer token by default. The
token file is `~/.config/gen_agent_server/token`, created with mode 0600.
Binding to anything else is refused without `--allow-remote`, because
personas can grant agents shell access. See `mix help gen_agent_server.serve`.

`--config PATH` replaces the bundled personas and base options. For example,
[`examples/cross-review.json`](examples/cross-review.json) adds personas in
which one model family implements and another reviews. See
[`examples/README.md`](examples/README.md).

### Discovering tool output schemas

Use MCP `resources/list` to discover the schema resources. Read
`gen-agent-server://schemas` with `resources/read` for a small index of
tools with published schemas. Fetch just the version you need.

The current contract, `gen-agent-server://schemas/monitor/v2`, adds lost
job counts and admin store health, including the writer queue length.
The v1 resource remains available for older responses. Each version describes the
`structuredContent` of successful `monitor` calls using JSON Schema
2020-12. Check `isError` before validating a result. The schema describes
both admin and runner responses. It contains no job data and reading it
does not grant access to either view. Check the response's `scope` to see
which fields are available.

### MCP telemetry

Attach local `:telemetry` handlers to these events. Both report `:duration`
in native monotonic units. Use `System.convert_time_unit/3` to convert it.

| Event | What it measures |
| --- | --- |
| `[:gen_agent_server, :mcp, :dispatch]` | One completed Snodo dispatch. Includes the operation, transport, JSON-RPC outcome and a registered tool name for tool calls. |
| `[:gen_agent_server, :mcp, :bridge, :forward]` | One HTTP round trip in the stdio bridge. Includes the operation, HTTP status, transport outcome, and request and response body sizes in bytes. |

A bridged call can produce both events in separate processes. Count calls at
one layer to avoid double counting. An HTTP rejection before dispatch only
appears on the bridge side. A JSON-RPC success can still carry a tool result
with `isError: true`. Check the result when deciding whether work succeeded.

The events omit prompts, request IDs, trace headers, tokens and response
content. Unknown names use fixed labels. Keep handlers fast and avoid calling
the monitored service from a handler. Library users can replace or disable
the dispatch sink with `GenAgentServer.MCP.runtime(instrumentation: nil)`.

### Host and Origin checks

The HTTP listener refuses (403) a request unless it has exactly one `Host`
header naming `localhost` or the bound address (IPv6 literals are compared as
addresses, so `[0:0:0:0:0:0:0:1]` is `::1`) with the bound port, which stops
DNS-rebinding pages from reaching a loopback server. A request may carry zero
or one `Origin` header; when present it must have been allowed with
`--allowed-origin ORIGIN` (repeatable, none by default, compared exactly
including scheme and port; IPv6 origins as `http://[::1]:3000`), otherwise it
is refused, as is a repeated `Origin`. `--allowed-origin` controls admission only: the endpoint
answers no CORS preflight, so it does not make the server usable from a
browser page. CLI clients and the bridge send no `Origin` and are unaffected.
The checks run before authentication, also with `--no-token`. A non-loopback
bind (`--allow-remote`) must therefore be reached through its bound IP. The
port must be fixed: `--port 0` (and a port-0 library listener) is refused,
because Host is pinned to the bound port.

### Admin and runner tokens

**Threat model.** The runner tier is defense in depth against accidental or
prompted escalation by agents and plugin sessions that call back into the
server. It is not a hard boundary: those clients run as the same OS user as the
server, so they can read the same files and processes. There is exactly one
runner principal. Everyone holding the runner token is the same subject; the
server keeps no per-client identity. Runner clients can therefore see, notify,
cancel and interrupt each other's `run` agents and jobs. The throwaway agents
of `run` stay runner-reachable for that reason.

The bearer token (`--token-file`) is the admin token. Add a second, restricted
token with `--runner-token-file PATH` (created with mode 0600 when missing,
like the admin one; it must differ from the admin token):

```sh
mix gen_agent_server.serve --http --runner-token-file ~/.config/gen_agent_server/runner-token
```

A client presenting the runner token can read, `run`, `submit`, `job_wait`,
`job_cancel` and `agent_notify`, using existing personas and agents. It cannot
call `persona_put`, `persona_delete`, `agent_start`, `agent_update`,
`agent_stop` or `agent_delete`. stdio mode is always admin. The runner token
and the admin token must differ, and a runner token without an admin token is
refused, also when embedding `GenAgentServer.MCP.http_child_spec/1`.

Which agents a runner can reach is an admin decision. Each agent has a
`runner_access` flag (boolean, default false; set it with `agent_start` or
`agent_update`, which are admin-only; it is persisted and shown in agent
reads). A runner may `submit` to, `agent_notify`, and `job_cancel` jobs on only
agents with `runner_access: true` and the throwaway agents of runner `run`
calls (any runner's, since runners share one principal). Any other target is rejected exactly like an unknown one, and
`agent_list` / `agent_get` show runners only reachable agents. Conversations
are shared by design: **a runner-accessible agent shares its conversation with
every runner and admin who submits to it**, so give runners dedicated agents
rather than ones that hold admin conversations.

`runner_access` must be a boolean wherever it is supplied (`agent_start`,
`agent_update`, the Elixir API and quarantine repair); `null` and strings are
rejected. When absent, `agent_start` defaults it to false and `agent_update`
leaves it unchanged. Access is checked and acted on in a single manager
operation for `submit`, `agent_notify` and `job_cancel`, and checked again at
dispatch: a runner-created job that is queued when access is revoked, or when
the agent is replaced by an update, fails with the code `not_permitted` and
never runs on the new definition.

`run` as a runner:

- must name an existing `persona`; the persona's resolved backend is the one
  checked and launched. There is no default persona: to offer one, configure
  a persona for runners. The top-level `backend` override is refused.
- may set only option keys that exist in that backend's schema and are
  neither `sensitive`, `internal` nor `secret`. `env` and the server's
  `watchdog_ms` and `hooks` are always refused, even when a backend
  describes them.
  Unknown keys, and any key set to `null`, are checked the same way. For a
  backend without a schema every override is refused. The check runs in the
  same manager operation that resolves the persona and launches the agent,
  on the raw override keys. The MCP error names the keys, never their values.

Reads are projected for runners. `persona_get`, `agent_get` and the lists
replace the value of every option the backend marks `sensitive`, `internal`
or `secret`, plus `env`, with `"[redacted]"`; all values are redacted for a
backend without a schema. An invalid (quarantined) agent shows runners only a
stable `"invalid"` status, without the reason. Runners never receive backend
free text: a launch or validation failure returns a structured code and, where
the server produced them, the offending option names, never backend messages
or values (admins keep the full diagnostics). Each job records privately
whether an admin or a runner created it (not part of any response). A runner
gets full details (prompt preview, result, error, progress, session id) only
for jobs a runner created. For admin-created jobs `job_get`, `job_wait`,
`job_list` and `job_cancel` return metadata only: id, label, agent, status,
timestamps, usage totals, and the job's labels when its agent had
`runner_access` at submission (a scoped principal: only on its own jobs). Job errors a runner sees, including on its own
jobs, are server-defined codes only (`backend_error`, `timeout`, `watchdog`,
`cancelled`, `not_permitted`, `invalid_options`, ...), never backend text. Only
errors the server itself generated may name options, from the runner's request
or the schema; anything a backend returned, also inside
`backend_start_failed`, maps to a generic code. Admin responses, job errors
included, are unchanged.

Recommended setup: the operator keeps the admin token for managing personas
and agents. Agents and plugin sessions get the runner token. The bridge (and
so the plugin launcher) uses whichever file `--token-file` /
`GEN_AGENT_SERVER_TOKEN_FILE` points at, so pass the runner file to
`init --token-file` with `--connect` or set `GEN_AGENT_SERVER_TOKEN_FILE`
when using the original Claude launcher. Both token variables
are scrubbed from agent environments. Tokens that the same OS user can read
are not a hard boundary: an agent running as that user with shell access can
read the admin token file. Use separate OS users or sandboxing where that
matters.

Agents do not inherit the server's own credentials. Every agent launch (CLI
backends with an `env` option) unsets `GEN_AGENT_SERVER_TOKEN`,
`GEN_AGENT_SERVER_TOKEN_FILE`, `GEN_AGENT_SERVER_RUNNER_TOKEN` and
`GEN_AGENT_SERVER_RUNNER_TOKEN_FILE` in the CLI's environment, plus any names
given with `--scrub-env NAME` (repeatable, or `GEN_AGENT_SERVER_SCRUB_ENV`,
comma separated; library option `scrub_env: [...]`). The adapters do this by
passing `false` for the variable in `env`. Explicit persona or agent `env`
still wins, so an operator can deliberately pass one through. The scrub is
applied at launch, before the option validation probe (`start_session/1`),
and is not stored or shown in reads.

Contract for custom CLI backends: declare an `env` option in the schema and
treat a `false` value as "unset this inherited variable" when starting the
child. A backend whose schema has no `env` option (for example an HTTP
backend that spawns nothing) is not failed: the manager logs one warning at
start that agents of that backend inherit the server environment.

For more than one restricted client, see "Scoped principals" below.

Tools: `backends_list`, `options_reference`, `persona_list/get/put/delete`,
`agent_list/get/start/update/stop/delete/notify`, `run`, `submit`, `job_wait`,
`job_get`, `job_list`, `job_cancel`, `job_changes`, `monitor`, `usage`.

### Scoped principals

The runner token is one principal shared by everyone who holds it. Scoped
principals add more restricted clients, each with its own token, each
reaching only what its scope allows. They are an addition: the admin token,
the runner token and their behaviour are unchanged, and a server without
principals behaves exactly as before.

A scoped principal is a runner first. Every runner rule applies (no admin
tools, `run` must name a persona and may set only runner-safe options, reads
are redacted, errors carry no backend text). The scope then narrows it:

| | Runner token | Scoped principal |
|---|---|---|
| Agents it reaches | every agent with `runner_access: true`, and every runner's `run` agents | agents with `runner_access: true` that are named in `agents` or carry every label in `agent_labels` (labels never match a `run` agent), plus its own `run` agents |
| `run` personas | any existing persona | only those in `personas` (none listed: no `run`) |
| `persona_list` / `persona_get` | all, redacted | only its personas, redacted |
| Jobs it sees | all, metadata only unless runner-created; a task's jobs only while it reaches the agent | its own, its session agent's, and jobs on agent launches it reaches now; nothing else |
| Full job details | jobs created with the runner token (not a principal's) | only the jobs it created |
| `submit`, `agent_notify` | reachable agents | agents in scope |
| `job_cancel` | jobs of reachable agents | its own jobs, and jobs it can read on agents in scope |
| `agent_message`, `hook_event`, `monitor`, `usage`, `task_get`, `task_list`, `task_update` | allowed | refused with `scope_unsupported` (not scope-aware yet) |

Configure them with `--principals-file PATH` (or
`GEN_AGENT_SERVER_PRINCIPALS_FILE`); an admin token is required:

```json
{
  "owner-a": {
    "token_file": "~/.config/gen_agent_server/principals/owner-a",
    "agent_labels": {"owner": "owner-a"},
    "agents": ["shared-reviewer"],
    "personas": ["builder", "reviewer"],
    "session_agent": "owner-a"
  }
}
```

- `token_file` is created with mode 0600 when missing, like the other token
  files. Every token (admin, runner, principals) must differ.
- `agents`, `agent_labels`, `personas` and `session_agent` are optional.
  Unknown keys are refused, so a typo cannot drop a restriction. Names follow
  the agent name rules (lower case, `a-z 0-9 _ -`).
- Embedding: `GenAgentServer.MCP.http_child_spec(principals: [{token, scope}])`
  with scopes from `GenAgentServer.Scope.new/2`. The Elixir API takes
  `scope:` on `list_agents`, `get_agent`, `list_personas`, `get_persona`,
  `submit`, `run`, `notify`, `cancel`, `get_job`, `await` and `list_jobs`.
  There the scope decides which jobs exist for the caller (others are
  `unknown_job` or left out); the jobs it returns are full maps. Redaction
  to metadata is done by the MCP tools.

**Session agent and delegation.** Set `session_agent` to the agent whose
session holds the principal's token (for example an agent that the host runs
with this token in its MCP configuration). While that agent runs a job, every
`submit` or `run` from the principal is a child of that job: the server sets
`parent_job` itself, so the delegation limits (see "Delegation lineage")
apply and cannot be skipped by leaving `parent_job` out. Stating a different
`parent_job` is refused. When the session agent runs no job, calls are
top-level. The session agent's own jobs are visible to the principal as
metadata (they are the parents of its jobs); the agent itself is reachable
only if the scope also selects it.

The server decides by whether the session agent is busy, not by which
process called. Keep the token in the session agent's configuration only: a
`run` agent or worker that also holds it would attach its calls to the
session agent's job (depth 1, so only the fan-out limit binds), and once that
job ends its calls are top-level with no limits. Under this inference,
delegation depth is effectively 1. A `session_agent` that is not an agent
name is refused; one that names no existing agent never runs a job, so every
call is top-level.

**Revocation and changes.** Scopes are read at start; remove a principal or
change its scope and restart to apply. A queued job of a principal fails with
`not_permitted` if its agent leaves the scope before dispatch (runner access
revoked, the agent replaced by an update, or a label change for an
`agent_labels` scope). Which principal created a job is kept privately with
the job (persisted by the job store, never in a response), so a principal
keeps full details of its jobs across restarts.

**Limits.** Principals run as the same OS user as the server, like the runner
token: this is defense in depth, not a hard boundary. A principal's `run`
agents still share the runner token's reach (a plain runner can reach them),
since the runner token is the wider of the two. The runner token sees a
principal's jobs on agents it reaches, as metadata only. The principal's
name is its identity across restarts: a new principal given an old name gets
full details of the old one's jobs.

### Monitoring live work

Use `bin/gas monitor '{"limit":5}'` or `GenAgentServer.monitor(limit: 5)`
to inspect the queue without fetching transcripts. The snapshot includes
running and queued counts, the oldest queue age, an oldest-first sample of
active jobs and the number omitted. The sample defaults to 10 jobs and
accepts limits from 1 to 50. Terminal counts cover retained jobs and fall
as jobs expire. With job retention enabled, these counts include restored outcomes.

For a running job, compare `event_count` and `last_event_age_ms` across
snapshots. A null age means no stream event has arrived. A quiet interval
alone cannot tell you whether the provider is stuck. `elapsed_ms` starts at
submission. `queue_ms` stops increasing at dispatch. Use the job ID with
`job_get` for details or `job_wait` to wait for a particular result.

Admins also see global limits, backend load and limits, the backend for
each sampled job and why a job is queued. An agent can be busy even when
its backend has a free slot. The capacity view includes up to 20 backends,
prioritizing saturated ones. Invalid UTF-8 names and names over 64 bytes
are omitted from capacity and appear as null on jobs. A null limit means
no numeric limit is configured.

The MCP server derives the scope from the authenticated caller. Runners
see counts and samples for runner-created work on accessible agents, plus
retained outcomes of their one-off runs. They cannot see global capacity,
backend names or queue reasons. Filtering happens before counting and
sampling. All clients using the runner token share this scope. The Elixir
API defaults to admin and accepts `role: :runner` for a restricted view.

Queued work stays visible during automatic agent restarts. Restoring access
to the same agent restores its retained counts. Reusing a removed agent's
name does not. Each snapshot scans retained jobs inside the scheduler.
Leave time between polls and use `job_wait` when waiting on a known job.

### Following job changes

Admins can call `job_changes` to follow jobs without scanning the full list
on every poll. The first call returns a bounded monitor snapshot and a cursor
from the same scheduler turn. Store the cursor after processing the snapshot.

```elixir
%{"snapshot" => snapshot, "cursor" => cursor} = GenAgentServer.job_changes()
page = GenAgentServer.job_changes(cursor: cursor, limit: 20)
```

Over MCP, call `bin/gas job_changes` and pass the returned cursor back in
`bin/gas job_changes '{"cursor":"…","limit":20}'`. Treat the cursor as opaque.
Each change contains only a job ID, status and the job's labels; the
snapshot does not carry labels. A job can appear several
times in order as it moves from queued to running to a terminal state.
Advance to the returned cursor after processing each page. Drain pages
while `has_more` is true, then pause before polling again. Reusing an old
cursor can replay changes. The limit defaults to 10 and accepts 1 through 50.

The scheduler keeps 256 transitions in memory. If it restarts or the reader
falls behind, `resync_required: true` comes with a fresh snapshot and cursor
in place of a page. Rebuild from that snapshot and check
`omitted_active_jobs` before assuming the sample is complete. Progress
events and expiry do not generate transitions. A job may already have
expired when you try to fetch it. Runners can still use `monitor` for their
own scope.

An Elixir process in the same VM can subscribe instead of polling. The
snapshot and cursor are taken together with the subscription, then each
change arrives as a message with the feed cursor after it:

```elixir
{:ok, ref, %{"snapshot" => snapshot, "cursor" => cursor}} =
  GenAgentServer.subscribe_job_changes()

receive do
  {:job_change, ^ref, %{"id" => id, "status" => status, "cursor" => cursor}} -> ...
  {:DOWN, ^ref, :process, _pid, _reason} -> # the server stopped or restarted
end

:ok = GenAgentServer.unsubscribe_job_changes(ref)
```

`ref` is also the subscriber's monitor of the scheduler, so a server stop
or restart ends the subscription with a `:DOWN` under the same ref; subscribe
again once the server is back. A cursor from a message pages with
`job_changes` while it is within the last 256 transitions. No message
arrives after `unsubscribe_job_changes` returns. The subscription is admin
only and has no MCP tool: MCP clients keep paging `job_changes`. Messages
queue in the subscriber's mailbox without limit, so a subscriber that cannot
keep up should page instead.

### Polling without loading results

Use `"view":"summary"` on `job_list`, `job_get` and `job_wait` to read job
IDs, status and timestamps. Where the caller can see progress, a summary
also includes event and tool-call counts. It omits prompts, labels, output,
activity text, errors and usage. The same option is available as
`view: :summary` on `GenAgentServer.list_jobs/1`, `get_job/2` and `await/3`.

```sh
bin/gas job_list '{"status":"running","limit":5,"view":"summary"}'
bin/gas job_wait '{"job_id":"job_…","wait_seconds":30,"view":"summary"}'
bin/gas job_get '{"job_id":"job_…"}'
```

Omit `view` or use `"full"` for the usual response. Lists still return brief
entries. Reading a summary leaves the full result available until job expiry
or, with in-memory storage, a server restart.

### Watching known jobs from the shell

```sh
bin/gas watch job_abc job_def --interval 2 --timeout 300
```

Pass up to 20 job IDs. The command requests a `job_get` summary for each
unfinished job and prints one JSON line at first observation and whenever
its status or visible counters change. A runner may receive only the ID
and status. The watcher skips unchanged observations and stops polling
settled jobs. It can miss transitions between polls.

Press Ctrl-C to detach, then run the command again with the same IDs while
the server retains them. A timeout or interrupt leaves the jobs alone.
Exit code 0 means all observed jobs reached terminal states. Check each
status for success or failure. Both `lost` and `failed` are terminal and count
toward exit code 0. Inspect files before retrying lost work. If a job is unknown or expires, the command
keeps watching the others and exits with 1 when they finish.
Other watch errors return 1, invalid arguments 2,
timeouts 124 and interrupts 130. See `bin/gas watch --help` for limits.

### Sending prompts from the shell

`bin/gas` calls the HTTP server with the admin token by default. To use the
runner role, set `GEN_AGENT_SERVER_TOKEN_FILE` to your runner token file.

```sh
bin/gas run '{"persona":"reader","wait_seconds":0}' --file prompt=task.txt
bin/gas submit '{"agent":"reviewer"}' --file prompt=- < review.txt
bin/gas job_get @job.json
bin/gas job_get - < job.json
```

Use `@path` or `-` for a whole JSON object, such as `{"job_id":"job_…"}`.
Use `--file KEY=PATH` for individual strings. The client reads UTF-8 locally
and preserves line endings and shell characters. You can repeat `--file`
with different keys and use stdin once. A JSON string like `"@notes"`
stays literal. A key supplied both in JSON and with `--file` is an error.

### Hooks (experimental)

`submit` and `agent_notify` start a new turn, after the current one ends.
With hooks, a message reaches an agent that is busy with a turn at its next
tool call:

```sh
bin/gas agent_message '{"agent":"worker","from":"lead","text":"Use the v2 API."}'
```

The model sees the message as context added after the tool result. The text
says it is a message from another agent, not from the user. A message queued
while the agent is idle arrives with its next prompt.

Set up:

- The server must serve HTTP with a runner token file
  (`--http --runner-token-file PATH`).
- An admin sets the server option `"hooks": true` on a persona or agent.
- The agent needs `runner_access: true`. Because of that, `run` with a hooks
  persona works only from a runner client.
- Only the `claude` backend is supported. The agent cannot set its own
  `settings` or `bare: true` (Claude skips hooks in bare mode), neither as
  options nor as `--settings` or `--bare` in `extra_args`.

The server then launches Claude with command hooks (`SessionStart`,
`UserPromptSubmit`, `PostToolUse`, `Stop`, `SubagentStart`, `SubagentStop`)
that run
`bin/gas hook --agent NAME --generation G --url URL --token-file PATH`. The
wiring is in the command, not the environment: Claude Code applies the `env`
block of the user's `~/.claude/settings.json` to hook commands, so
`bin/gas hook` ignores the `GEN_AGENT_SERVER_*` variables. It also ignores
proxy settings and does not follow redirects, so the token goes only to
`URL`, which must be plain `http://` (the server writes it from the
listener's address, so `--host 127.1` gives `127.0.0.1`). `bin/gas hook` sends the server only the event name and tool name. The
server keeps per-agent counters (events, last event and tool, time, pending
and dispatched messages) and shows them under `hooks` in `agent_get`. It
never stores tool input, output or prompts.

`G` identifies one launch of the agent; every launch gets a new one. A hook
from an earlier launch, or from an agent that is not running or whose
manager has exited, gets no output and takes nothing from the inbox.

Each agent's inbox holds up to 20 messages of up to 4 KiB each. It lives in
memory and is cleared when the agent stops or the server's manager restarts.
Messages to an agent whose process is not running (crashed or exited) are
refused; ones already queued wait for its next launch. `from` is a label the
sender picks; the server does not verify it.

Delivery is at most once. The server hands each message to a hook once and
counts it as dispatched. If the hook then times out or fails before Claude
reads its output, the message is lost.

Limitations:

- **Hooks fail open.** `bin/gas hook` has one 3 s deadline for reading the
  event, calling the server and writing its output. If the server is down,
  slow or rejects the call, it prints nothing, writes one line to stderr and
  exits 0. If stdout or stderr is closed or blocks, it exits 0 silently. The
  agent continues either way.
- **Hooks are not a security boundary.** The runner token file's path is in
  the hook command line, and the agent's own processes, including its tool
  calls, can read that file and act as a runner client.
- **Runner clients share one principal.** Any client with the runner token can
  queue messages for, and drain the inbox of, every hooks agent. Scoped access
  is tracked in #153.
- **Only Claude is supported so far.**

### Live delivery

A Claude agent with the backend option `"mode": "duplex"` keeps one CLI process
open across turns, so `agent_message` (or `GenAgentServer.message/3`) can reach
it directly, without hooks. The default is `"per_turn"`. Only an admin sets
`mode`, on a persona or agent; a runner's `run` cannot override it.

Joined input is information, not an instruction: the model may ignore it. To
give a new instruction, use `submit`.

The sender label is self-asserted and the text is framed as not from the user,
but that framing is not a security boundary: in a live test a smaller model
followed an instruction embedded in a message. Send live messages only to
agents whose tools you would trust with that sender's input.

Each call takes one route, named in the response:

| `route` | When | What happens |
| --- | --- | --- |
| `live` | a turn is running | The text joins it. A turn that makes no further tool call sees it only next turn. |
| `context` | no turn is running | The text is context for the next turn; no turn starts. |
| `hook` | no live delivery: per-turn mode, or a duplex agent with no CLI process yet | The hooks inbox above, for agents with `"hooks": true`. |

Without live delivery or hooks the call is an error naming `submit` and
`agent_notify`. Any other delivery failure (too many pending, a timeout, a
failed write) is returned as an error and no other route is tried, because the
message may already have arrived. Check before sending it again.

The model is told the message is from another agent (`from`), not from the
user. The 4 KiB text and 64 byte `from` limits apply to every route, and runners
reach only agents with `runner_access: true`. `agent_get` shows `delivery` as
`live`, `hook` or `none`. `live` means the agent was launched for it; a duplex
agent has no CLI process before its first turn.

### Tasks (experimental)

A task is a small durable record beside a job, so a coordinator can run work
and come back to it. Tasks exist only when the server has a task store:

```sh
mix gen_agent_server.serve --http --state ~/.local/share/gen_agent_server/state.json \
  --task-state ~/.local/share/gen_agent_server/tasks.db \
  --runner-token-file ~/.config/gen_agent_server/runner-token
```

Alternatively set `GEN_AGENT_SERVER_TASK_STATE`, or pass
`task_store: {GenAgentServer.TaskStore.SQLite, path: path}` to `start_link/1`.
The SQLite store needs the optional `{:exqlite, "~> 0.33"}` dependency. Without
a task store the task tools answer "tasks are not enabled". Keep `--state` too,
so that task agents and their conversations survive a restart.

| State | Meaning | How a task gets there |
| --- | --- | --- |
| `not_started` | recorded, no prompt accepted yet | only in the `task.created` event |
| `working` | a prompt is queued or running | `task_start`, `task_message` to an idle task, the worker |
| `needs_input` | waiting for an answer | the worker |
| `ready_for_review` | the work ended | the job completes while `working`, or the worker |
| `stopped` | blocked, failed or halted | the job fails, is cancelled or lost, `task_stop`, the worker, a restart |
| `done` / `dropped` | closed for good | only `task_close` |

A `needs_input`, `ready_for_review` or `stopped` set by the worker survives its
job completing. A job that does not complete stops the task and puts the error
code in `last_report`; otherwise `last_report` is the worker's report or, if it
made none during that job, the start of the result (4 KiB at most).

The record and its `idempotency_key` are saved before the agent starts. If the
server dies in between, the next boot takes over the job `task_start` itself
submitted. If there is none, if the accepted job cannot be saved (it is then
cancelled, but the backend may already have run it) or if the server does not
answer during the start, the task is `stopped` with `last_report` "start
interrupted", and a repeated `task_start` returns it without starting anything.
The prompt is not kept: `task_message` it if the agent exists, otherwise close
the task and start another with a new key. A job the server accepted but did not
answer for may still run; `task_close` stops the agent.

A task belongs to the agent launch it created. A later agent with the same name
gives no access to the task, takes no `task_message` and is not stopped by
`task_close`. One limit: a live, context or hook `task_message` is delivered by
agent name. The launch is checked just before, but if the task agent is deleted
and another is created under its name between the check and the delivery, the
new agent receives the text.

| Tool | Access | What it does |
| --- | --- | --- |
| `task_start` | admin | Record a task, start the agent `task-<id>` from `persona`, submit `prompt`. With `idempotency_key`, a repeat returns the same task. |
| `task_get` | admin, runner | The record, its job's status and its last 10 events. |
| `task_list` | admin, runner | Compact rows by `state`, `tag`, `owner`, `updated_since`, newest first. |
| `task_update` | admin, runner | The worker's report: `state`, `report` (4 KiB), `question` (1 KiB), up to 8 `options` of 200 bytes, up to 20 `outputs` of `{label, url}`. |
| `task_message` | admin | While the job is unfinished, `agent_message`; otherwise the next prompt. |
| `task_stop` | admin | Cancel the job, state `stopped`. |
| `task_close` | admin | `done` or `dropped`, with an optional `note`; stops the job and the agent. |
| `task_changes` | admin | Events after a `cursor`; without one, a snapshot of open tasks and a cursor. |

Runner clients see and update only tasks whose agent has `runner_access: true`,
and do not get reports, questions, options or outputs back, nor the `parent_id`
of a task they cannot reach. The jobs of a task agent follow the task: while a
runner cannot reach it (also once it is closed), `job_list`, `job_get`,
`job_wait`, `job_cancel` and `usage` leave them out. A worker that calls
`task_update` with the runner token therefore needs its task started with
`runner_access: true`, and a persona that gives it this server's MCP tools. The
first prompt ends with a line naming the task id.

Events (`task.created`, `task.working`, `task.needs_input`,
`task.ready_for_review`, `task.stopped`, `task.done`, `task.dropped`, and
`task.updated` for a new report, question or output) carry ids, state, owner,
tags and title, never prompts, reports or questions. Each is saved in the same
transaction as its record. After a restart, a `working` task whose job is gone
becomes `stopped` with `last_report` "server restarted"; nothing is resubmitted.
The database holds reports and questions and is mode 0600: protect it.

A coordinator takes a cursor, starts a task and follows it, using `bin/gas`:

```sh
gas task_changes
# {"snapshot": {"tasks": [], "omitted_tasks": 0}, "cursor": "0", ...}
gas task_start '{"title": "Fix the flaky test", "persona": "reader",
  "prompt": "Find why it flakes.", "idempotency_key": "flaky-1", "runner_access": true}'
# {"task": {"id": "task_4f1c09ab77de", "state": "working", ...}, ...}
gas task_changes '{"cursor": "0"}'
# events: task.created, task.working, then task.needs_input if the worker asks
gas task_get '{"task_id": "task_4f1c09ab77de"}'
gas task_message '{"task_id": "task_4f1c09ab77de", "text": "Use the fake clock."}'
gas task_close '{"task_id": "task_4f1c09ab77de", "outcome": "done"}'
```

The worker asks its question with:

```json
{"task_id": "task_4f1c09ab77de", "state": "needs_input",
 "question": "Fake clock or longer timeout?", "options": ["fake clock", "timeout"]}
```

Task agents are persistent agents, so open tasks count toward `max_agents`
until closed. Claim and lease, approvals and topics are later slices of #194.

## Claude Code and Codex plugins

Install `gen-agent-runner` from a trusted checkout with Elixir and Mix on
your PATH. Both clients get the `agents` MCP server and the `agent-runner`
delegation skill. If you already configured this server by hand, remove
the duplicate entry first. For the original Claude marketplace, run
`claude plugin disable gen-agent-runner@gen-agent-server` before switching.

```sh
mix deps.get
mix gen_agent_server.init --dry-run
mix gen_agent_server.init
```

The dry run prints the target paths and planned actions without writing
plugin files or calling either client. By default, init uses whichever
clients it finds. Pass `--host claude` or `--host codex` to configure just
one. It registers a local marketplace through each client's CLI at user
scope. Restart the client, then ask it to call `persona_list` on the
`agents` server. This check does not start a worker.

**Private sessions.** The command above selects `--stdio` explicitly.
Each client starts a private server with admin access. Workers use the
client's starting directory unless `GEN_AGENT_SERVER_WORKDIR` is set.

**One shared server.** Start the service in one terminal. Choose a
working directory and personas suitable for all users of the runner token.

```sh
mix gen_agent_server.serve --http --workdir "$PWD" \
  --runner-token-file ~/.config/gen_agent_server/runner-token
```

In another terminal, from the same checkout, register both clients against
that service. Supply the **runner** token file. The plugin stores its
absolute path and the loopback URL. The bridge reads the token at startup.
Init refuses the default admin token file. For custom paths it cannot
verify the token's role, so check access before delegating work.

```sh
mix gen_agent_server.init --connect http://127.0.0.1:4790/mcp \
  --token-file ~/.config/gen_agent_server/runner-token
```

Restart both clients. With the bundled personas, ask each to call
`persona_get` for `codex-reader`. Its sandbox setting should be
`[redacted]` with runner access. All clients using this token share
one identity and can select any configured persona, including writable
ones. User-level plugins can also load in worker CLIs. Use separate
profiles for workers that should have no access to the plugin.

**Updates and removal.** Keep the checkout available. The installed
plugin runs `plugin/bin/gen-agent-server` by absolute path and uses
the code currently in that checkout. Rerun the same
init command after moving or updating the checkout. Running init without
the two connection flags switches selected clients back to private mode.
Each client has its own marketplace under
`${XDG_DATA_HOME:-~/.local/share}/gen_agent_server/marketplace/`.
If a host command fails, earlier steps stay applied. Fix the reported
problem and rerun init.

```sh
claude plugin uninstall gen-agent-runner@gen-agent-server-local --scope user
claude plugin marketplace remove gen-agent-server-local
codex plugin remove gen-agent-runner@gen-agent-server-local
codex plugin marketplace remove gen-agent-server-local
```

These commands unregister the plugins. They leave the checkout, generated
marketplace files and any shared service in place. Stop a foreground service
with Ctrl-C. Collect job results first.

### Original Claude Code marketplace

For a single session, use `claude --plugin-dir /path/to/gen_agent_server/plugin`.
The existing Claude-only marketplace also remains available.

```sh
export GEN_AGENT_SERVER_HOME=/path/to/gen_agent_server
claude plugin marketplace add "$GEN_AGENT_SERVER_HOME"   # or genagent/gen_agent_server
claude plugin install gen-agent-runner@gen-agent-server
```

Keep `GEN_AGENT_SERVER_HOME` set when starting Claude Code because the
marketplace copies only `plugin/`. This original launcher follows
`GEN_AGENT_SERVER_URL` and `GEN_AGENT_SERVER_TOKEN_FILE` for shared
sessions. The init command above sets the transport explicitly.

## Development

```sh
mix test      # uses a deterministic fake backend; no CLI or API calls
```

Dependencies come from Hex. To work against a local
[gen_agent](https://github.com/genagent/gen_agent) checkout, set
`GEN_AGENT_PATH` (for example `GEN_AGENT_PATH=../gen_agent mix test`).

`docs/LAYERING.md` describes what belongs in gen_agent, in this
application, and in user configuration.

## History

Versions up to 0.6.0 were a different, Ensemble-based server with
instances, profiles and optional extensions. Starting with 0.7.0 this
repository holds the runner described above. The earlier code is kept on
the `archive/ensemble-server` branch and the `ensemble-server-final` tag.

## License

MIT. See [LICENSE](LICENSE).
