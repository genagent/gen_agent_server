# Standalone MCP server

Hosting MCP over HTTP or stdio requires the optional `:snodo` dependency.
The stdio bridge forwards to a remote server and starts OTP's TLS applications
when it forwards over HTTPS. If only the bridge needs TLS in a self-contained
Mix release, set `applications: [asn1: :load, public_key: :load, ssl: :load]`
in the release configuration. Keep the startup modes required by any other
release applications that depend on these OTP applications.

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
[`examples/cross-review.json`](https://github.com/genagent/gen_agent_server/blob/main/examples/cross-review.json) adds personas in
which one model family implements and another reviews. See
[`examples/README.md`](https://github.com/genagent/gen_agent_server/blob/main/examples/README.md).

## Select the tools a listener exposes

Set `mcp.tools` in the `--config` JSON to limit what a stdio or HTTP listener
lists and accepts. A listener for review jobs can expose the tools to choose
a persona, start work, and inspect, wait for or cancel it.

```json
{
  "mcp": {
    "tools": {
      "allow": ["persona_list", "run", "job_get", "job_wait", "job_cancel"]
    }
  }
}
```

With no `allow` list, selection starts from the full catalog. An empty
`allow` list disables all tools. Use `deny` to remove names from the
selection. If a name appears in both lists, `deny` wins. Both lists must use
registered tool names. The server rejects unknown or duplicate policy fields
and invalid values at startup. An allow list excludes tools added in a later
release until you opt in. A deny list keeps newly registered tools available.

In Elixir, pass the same map as `tools: %{"allow" => ["persona_list", "run",
"job_get", "job_wait", "job_cancel"]}` to `GenAgentServer.MCP.serve_stdio/1`
or `GenAgentServer.MCP.http_child_spec/1`. Restart the listener to change the
selection. A stdio bridge uses the remote HTTP listener's selection. Enabled
tools still apply the caller's permissions and response redaction. Configure
the tools available inside a worker turn separately with the persona's
`options.tools`.

## Discovering tool output schemas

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

## MCP telemetry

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

## Host and Origin checks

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

## Admin and runner tokens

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

Which jobs a runner sees follows the same reach. By default
(`runner_job_visibility: :reachable`), `job_list`, `job_get`, `job_wait` and
`job_cancel` show the plain runner token:

- its own jobs (submitted or `run` with the runner token, not a scoped
  principal's), whatever became of their agent, as a scoped principal
  always sees its own;
- other jobs only if they ran on the same agent definition the runner can
  reach now. A definition keeps its identity across updates and crash
  restarts; it changes when the agent is deleted and created again under
  the same name, and, with the default in-memory agent store, when the
  server restarts (seeded agents get a new identity). Use a durable agent
  store (`--state`, or `store:`) to keep runner-visible history across
  restarts.

Jobs of agents closed to runners, of an agent since closed, or of an
earlier agent under the same name read as unknown. Pass
`runner_job_visibility: :all` to `start_link/1`, or
`"runner_job_visibility": "all"` in the `serve` config file, for the
earlier behaviour: every job except those of task agents the runner cannot
reach, admin jobs as metadata. Scoped principals follow their scope either
way. `usage` is not filtered by this rule: a runner's usage totals still
list closed and deleted agents. In-VM, `get_job/2`, `await/3` and
`list_jobs/1` apply the rule with `actor: :runner`, and
`GenAgentServer.job_hidden_from_runners?/2` checks a single job (see
"Serving runners in-VM" in the library guide).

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
`job_get`, `job_list`, `job_cancel`, `job_changes`, `job_events`, `monitor`, `usage`.

## Scoped principals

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
| Jobs it sees | its own, and jobs on agent definitions it reaches now (metadata only unless runner-created); with `runner_job_visibility: :all`, all, as before | its own, its session agent's, and jobs on agent launches it reaches now; nothing else |
| Full job details | jobs created with the runner token (not a principal's) | only the jobs it created |
| `submit`, `agent_notify` | reachable agents, except task agents | agents in scope, except task agents |
| `job_cancel` | jobs of reachable agents | its own jobs, and jobs it can read on agents in scope |
| `task_update` | tasks whose agent it reaches, with the task's `report_key` | tasks whose agent launch it reaches, with the task's `report_key`; with `session_agent`, only that agent's task |
| `agent_message`, `hook_event`, `monitor`, `usage`, `task_get`, `task_list` | allowed | refused with `scope_unsupported` (not scope-aware yet) |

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
  `submit`, `run`, `notify`, `cancel`, `get_job`, `await`, `list_jobs` and
  `task_update`.
  There the scope decides which jobs exist for the caller (others are
  `unknown_job` or left out); the jobs it returns are full maps. Redaction
  to metadata is done by the MCP tools.

**Session agent and delegation.** Set `session_agent` to the agent whose
session holds the principal's token (for example an agent that the host runs
with this token in its MCP configuration). At submission, the scheduler sets
`parent_job` from that agent's running job. A stated `parent_job` must match
that job while it runs. With an idle or absent session agent, calls without
`parent_job` are top-level and calls with one use the ordinary parent checks.
The session agent's own jobs are visible to the principal as metadata. Its
agent is reachable only if the scope also selects it.

Keep the token in the session agent's configuration. All callers that use
that token share the running job's fan-out budget. The child depth is the
parent's recorded depth plus one. See
[Delegation lineage](library.md#delegation-lineage) for the limits.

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

## Monitoring live work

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
If `job_wait` reaches its timeout, it returns the latest job snapshot.
Ending the wait leaves the job running or queued. Use `job_cancel` to stop it.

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

## Following job changes

Admins can call `job_changes` to follow jobs without scanning the full list
on every poll. The first call returns a bounded monitor snapshot and a cursor
from the same scheduler turn. Store the cursor after processing the snapshot.

```elixir
%{"snapshot" => snapshot, "cursor" => cursor} = GenAgentServer.job_changes()
page = GenAgentServer.job_changes(cursor: cursor, limit: 20)
```

Over MCP, call `bin/gas job_changes` and pass the returned cursor back in
`bin/gas job_changes '{"cursor":"…","limit":20}'`. A client may store the
cursor (in a database, across its own restarts) and pass it back later to
the server that issued it.
Each change contains only a job ID, status and the job's labels; the
snapshot does not carry labels. A job can appear several
times in order as it moves from queued to running to a terminal state.
Advance to the returned cursor after processing each page. Drain pages
while `has_more` is true, then pause before polling again. Reusing an old
cursor can replay changes. The limit defaults to 10 and accepts 1 through 50.

The cursor format is stable:

- It is `<epoch>:<position>`: `epoch` is 32 lowercase hex characters and
  `position` a decimal integer without leading zeros. A cursor is at most
  53 bytes and case-sensitive.
- Two cursors with the same epoch are ordered by position.
- A cursor is valid only for the server instance that issued it.
- A cursor from an epoch the server no longer holds gets a resync. With the
  current epoch, a position beyond the latest is `invalid_cursor`, and so is
  any other shape.

Current behaviour, not part of that contract: a new epoch is chosen at
random each time the scheduler starts (a server restart, or a restart of
the `Jobs` process), and the position counts the transitions recorded in
that epoch, so `<epoch>:<n>` returns those after the first `n` while they
are retained. Use only cursors the server returned.

With a durable job store, a restart records every job that was queued or
running as `lost` before the first snapshot, so the resync's cursor is
already past those changes. After a resync, `job_get` the jobs you were
tracking to learn their outcome.

The scheduler keeps 256 transitions in memory. If it restarts or the reader
falls behind, `resync_required: true` comes with a fresh snapshot and cursor
in place of a page. Rebuild from that snapshot and check
`omitted_active_jobs` before assuming the sample is complete. Progress
events and expiry do not generate transitions. A job may already have
expired when you try to fetch it. Runners can still use `monitor` for their
own scope.

To replay what the server still keeps, pass `from: :oldest` instead of a
cursor (`bin/gas job_changes '{"from":"oldest","limit":50}'`). The page starts at the oldest
transition retained in the current run and carries `"complete"`: true when
nothing has been dropped yet, so it starts at the run's first transition
(the jobs recovered as `lost` included). Continue with the returned cursor
as usual. `from` cannot be combined with `cursor`. When `"complete"` is
false, earlier transitions are gone: `job_get` the jobs you track and list
retained jobs (`job_list`, compare `submitted_at` and `finished_at`) for
the ones you never saw. Jobs that already expired cannot be recovered.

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

`subscribe_job_changes(from: :oldest)` also returns `"changes"`, every
transition retained in the current run, oldest first and ending at
`"cursor"`, and `"complete"` (as in `job_changes`). With the messages that follow, that is one
unbroken chain from the earliest point still kept, which a subscriber that
resubscribes after a restart can use to see the jobs lost at its start.

`ref` is also the subscriber's monitor of the scheduler, so a server stop
or restart ends the subscription with a `:DOWN` under the same ref; subscribe
again once the server is back. A cursor from a message pages with
`job_changes` while it is within the last 256 transitions. No message
arrives after `unsubscribe_job_changes` returns. The subscription is admin
only and has no MCP tool: MCP clients keep paging `job_changes`. Messages
queue in the subscriber's mailbox without limit, so a subscriber that cannot
keep up should page instead.

## Polling without loading results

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

## Progress notifications during a wait

MCP clients can request progress notifications on `run`, `submit` and
`job_wait` by giving the request a progress token. On a transport that
supports notifications, a wait samples the job's visible event counter and
reports increases. The value is a count of observed events. A quiet job can
stay at the same count, and several events may appear in one update.

Each wait still has one observation deadline set by `wait_seconds`.
Progress leaves the worker's execution deadline and final result alone.
When a wait returns an active job, save its ID and use `job_wait` again or
poll `job_get` with `"view":"summary"`.

## Waiting for a set of jobs

Call `job_wait_many` with up to 32 job IDs and a `mode` of `"any"` or
`"all"`. A job that is already terminal counts toward the condition. The
response contains a `jobs` array in request order, with repeated IDs collapsed
to their first occurrence. An empty list or a missing, expired or inaccessible
job returns an error for the request.

```sh
bin/gas job_wait_many '{"job_ids":["job_…","job_…"],"mode":"any","wait_seconds":30,"view":"summary"}'
```

The wait returns snapshots when the condition is met or its timeout expires.
Check each status to see which jobs finished. Other jobs can continue after
the response, and reading a result leaves it available for future reads.
The Elixir API is `GenAgentServer.await_many(ids, mode, timeout_ms, opts)`,
where the mode is `:any` or `:all`. Use `GenAgentServer.RunnerView.await_many/4`
when returning those snapshots to a runner.

## Polling one job's event journal

Call `job_events` with a job ID to read normalized event kinds and UTC
receipt times. Runners and scoped principals can read the journal of their
own visible jobs. The journal records the best-effort stream and omits
tool names, inputs and outputs, generated text, and backend errors.

```sh
bin/gas job_events '{"job_id":"job_…","limit":20}'
bin/gas job_events '{"job_id":"job_…","cursor":"…","limit":20}'
```

Save the returned `cursor` to resume after the page. A true `has_more`
means another page is immediately available. A true `gap` means the page
starts at the oldest retained event because the cursor fell behind, belonged
to another journal, or referred to a journal lost at restart. The server
keeps up to 64 events per retained job. The tool is an immediate observation
and leaves the job's execution deadline alone. Use `job_get` for the full
result after the job finishes.

## Watching known jobs from the shell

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

## Sending prompts from the shell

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

## Hooks (experimental)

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

## Live delivery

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

## Tasks (experimental)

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
The prompt is not kept: `task_message` it if the agent exists (that first
prompt gets the closing line naming the task and the report tool, with a
new report key), otherwise close the task and start another with a new
`idempotency_key`. An accepted job may still run if the server stops before
answering. `task_close` stops the agent. On startup, saved task agents wait
for the task-store check before they launch. A committed close removes the
matching agent definition before it can run again. If `task_close` says the
server did not answer in time and the outcome is unknown, read the task with
`task_get` before retrying.

If the scheduler restarts during a close, later jobs for the same agent
incarnation stay queued until recovery resolves that close. The built-in
in-memory task store keeps records across child-process restarts and loses
them when the server stops.

A task belongs to the agent launch it created. A later agent with the same name
gives no access to the task, takes no `task_message` and is not stopped by
`task_close`. One limit: a live, context or hook `task_message` is delivered by
agent name. The launch is checked just before, but if the task agent is deleted
and another is created under its name between the check and the delivery, the
new agent receives the text.

| Tool | Access | What it does |
| --- | --- | --- |
| `task_start` | admin | Record a task, start the agent `task-<id>` from `persona`, submit `prompt`. With `idempotency_key`, a repeat returns the same task. `labels` go on the task agent, so every job of the task carries them. |
| `task_get` | admin, runner | The record, its job's status and its last 10 events. |
| `task_list` | admin, runner | Compact rows by `state`, `tag`, `owner`, `updated_since`, newest first. |
| `task_update` | admin, runner, scoped (see Scoped principals) | The worker's report: `state`, `report` (4 KiB), `question` (1 KiB), up to 8 `options` of 200 bytes, up to 20 `outputs` of `{label, url}`. `report_key` is the key in the worker's prompt: required for runner and scoped callers. |
| `task_message` | admin | While the job is unfinished, `agent_message`; otherwise the next prompt. With `expected_question`, only if that is still the task's question (see below). |
| `task_stop` | admin | Cancel the job, state `stopped`. |
| `task_close` | admin | `done` or `dropped`, with an optional `note`; stops the job and the agent. |
| `task_changes` | admin | Events after a `cursor`; without one, a snapshot of open tasks and a cursor. |

A queued task job waits while `task_stop` or `task_close` saves the new state.
It is cancelled when the write succeeds and keeps its queue position if the
write fails.

To answer a `needs_input` question, pass the question with the answer as
`expected_question`, exactly as `task_get` returned it. The task must still be
in `needs_input` with that question. If its question is different, it has
none (cleared by a new state or by a next prompt, or the job ended and the
task stopped), or it has moved to another state while keeping the text,
nothing is sent and the error is `question_changed` (the MCP error text ends
in `(question_changed)`); read the task again and decide. The match is on
the exact text (tasks have no question id or revision). The check and the
send are one step of the task process, which also handles the worker's
`task_update`, so a report the server received after you read the task
cannot let your answer reach a newer question. A report still on its way
from the worker has not changed the question yet.

An answer with `expected_question` is read at once or not sent: it joins the
running turn (route `live`) or, when the job has finished, becomes the next
prompt (route `prompt`, which clears the question). It is never queued for
a hook or a later turn, where the worker could read it after asking another
question. It becomes the next prompt only once the task's job has finished:
a job still queued (behind the concurrency limit) or whose result is not yet
recorded would run beside it. When the answer can be neither, the error is
`delivery_failed` with kind `not_live` (the MCP error text ends in
`(delivery_failed: not_live)`), and nothing is sent; try again later. A `live` answer
does not clear the question, so the same `expected_question` still matches
until the worker reports; it does not detect an answer already given.

Without `expected_question` (or with it `null`), `task_message` sends
whatever the question is, by any route.

`labels` on `task_start` are the task agent's labels, validated as on
`agent_start` and set when it starts, so the first job and every later one
carry them, and `job_list` and `agent_list` filter by them. They are part of
what an `idempotency_key` compares. The task keeps the labels given at start
and `task_get` returns them (`{}` for tasks from before labels); `agent_update`
on the task agent changes its labels and those of later jobs, not the task's.
Unlike a `run` agent's, a task agent's labels can match a principal's
`agent_labels` selector, since only an admin starts tasks; the agent still
needs `runner_access: true` to be reached. That gives the principal the agent,
its jobs and `task_update` on the task, but not the other `task_*` tools,
which scoped principals cannot call yet.

Runner clients see and update only tasks whose agent has `runner_access: true`,
and do not get reports, questions, options or outputs back, nor the `parent_id`
of a task they cannot reach. The jobs of a task agent follow the task: while a
runner cannot reach it (also once it is closed), `job_list`, `job_get`,
`job_wait`, `job_cancel` and `usage` leave them out. A worker that calls
`task_update` with the runner token therefore needs its task started with
`runner_access: true`, and a persona that gives it this server's MCP tools.
Each task has a report key, made at `task_start`. The closing line of the
worker's first prompt gives it, with the task id and a request to keep it
private. The task store keeps only its SHA-256 hash, from the task's first
write; the key itself exists only in the call that submits that prompt. The
job's prompt preview is the prompt without that line. `task_update/2`
hashes a given key before it reaches the task process, so a crash report of
that process cannot hold it.

If that first prompt never ran (an interrupted start, or its job ended
before it started), the next `task_message` prompt gets the closing line
with a new key. Its hash replaces the stored one before that prompt is
submitted, and the first key no longer matches. After a task process restart,
recovery links the retry if the accepted job is still retained. The task
records whether the job carrying the key started when that job settles, is
stopped (`task_stop`), or is abandoned on recovery. If a stop or close reaches
the scheduler while the retry's acceptance is still pending, dispatch waits
for the task write. A committed stop or close cancels the retry before it
starts. A rejected task write releases the retry to run. After a task
process restart, the saved task determines whether to cancel or release a
held retry. Recovery lookups that need to be retried run without blocking
task lists or snapshots.

If the job carrying the key is gone and there is no record of it starting,
the next prompt gets a new key. A job adopted on recovery becomes the one
carrying the key.

- Runner and scoped callers must pass it as `report_key`. Admin callers may
  leave it out, and a key that is given must be the task's whoever gives it.
- A missing or wrong key is `unknown task`, as for a task the caller cannot
  reach. A key that is not a string of 1 to 128 bytes is `invalid_task`.
- Runner and scoped callers cannot `submit`, `agent_notify` or
  `agent_message` to a task agent (`unknown agent`), though they still reach
  it: its session holds the first prompt, and admins steer it with
  `task_message`.
- The key is never returned: not by `task_get`, `task_list`, task changes or
  events, and not in job previews. The task's key, wherever it appears in a
  field `task_update` stores (report, question, options, output labels and
  urls) or in a job's last reply that becomes the report, is replaced with
  `[redacted]` before it is stored, including when the key touches other
  text. `task_update/2` removes the caller's key from every field before
  sending the request.
  Job results are content runners do not get; an agent that repeats its
  prompt repeats the key into its job result, which admins can read and the
  file job store keeps.
- What a worker does with the key is up to it. A worker that passes its
  instructions to a `run` or `submit` of its own, with the runner token,
  puts the key in a job every runner may read. The closing line asks it not
  to.
- Apart from a first prompt that never ran, the key is sent once. A worker
  whose session is lost cannot get it again, and reports through an admin
  until a new task replaces it.
- A task stored before report keys has none. Until it closes, any runner
  that reaches it may report on it without a key (the rules below still
  apply), and a key given for it matches nothing.

So a worker holding the shared runner token, or a scoped token, reports only
on its own task.

Beyond the key, a scoped principal reports only on tasks whose agent its
scope reaches (its `agents` or `agent_labels`, with `runner_access`), and
with `session_agent` set only on that agent's task. An in-VM caller that
knows the calling agent passes `session_agent:` to `task_update/2` for the
same limit; a caller held to its session agent's task gets `parent_id` as
`null`. The caller's reach is read once, at the start of an update: an agent
relabelled out of a scope while that update runs does not stop it. That read
(and, for `session_agent:`, the bound agent's launch) happens in the caller's
own process before it reaches the task process, so an update waiting on a
stalled agent manager does not hold up other task calls. A restricted
update checks the agent incarnation when it reads the task and again before
saving the report. These checks run without waiting on the manager.

The first prompt's closing line names the tool to report with: `task_update`,
or the `:task_report_tool` library option when an embedding application
serves the report under its own name and calls `task_update/2` itself
(passing the worker's `report_key:` with `actor: :runner` or `scope:`, or as
admin after its own check that the caller is the task's worker). The option
changes only that line; this server's tool keeps its name, and `serve` has no
setting for it. With the option set, the worker needs the application's tool
instead of this server's.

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
