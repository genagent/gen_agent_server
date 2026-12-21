# Library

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

## Agent processes and restarts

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

## Option layers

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

## Backends and resume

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

### Working directories

Before each turn the agent checks the `working_dir` it launched with (or its
legacy alias `cwd`). If the directory has disappeared or is now a file, the
job fails with `cwd_missing` before the provider runs. Restore the directory
and submit a new turn to continue the same session.

`agent_get` and `agent_list` report `cwd_exists` as true, false, or null when
no directory was configured or its state is unknown. Runners see the flag
only for agents they can access. The check adds no path to the error.
A directory can still change after the check.

### Resume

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

### Repairing an invalid agent

An agent whose saved definition no longer validates (unknown or reserved
option, removed backend, a persona that broke) is listed with status
`invalid` and is never discarded or overwritten. Fix it in place with
`agent_update` (`options`, `replace_options`, `persona`, `backend`): on
success the agent is validated, started and moved back to the active agents.
If you fixed its persona instead, an empty `agent_update` reactivates it.
A failed repair leaves it invalid and unchanged. `agent_stop` removes it.

## Labels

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
  (only label matching follows the rule), so a host that serves runners
  itself projects them with `GenAgentServer.RunnerView` (see "Serving
  runners in-VM").
- Jobs recorded before job labels existed carry `labels: {}` for admins (no
  `labels` key for runners) and match only an empty filter.

## Serving runners in-VM

A host that serves runners from its own process (a web UI, a chat bot)
instead of over MCP applies the same two rules as the MCP adapter:

- **Which jobs.** A job the caller may not see reads as
  `{:error, {:unknown_job, id}}`, or is left out of the list.
- **What of each job.** Full details only for the caller's own jobs
  (backend error text replaced by a code, lineage to hidden jobs as
  `nil`), metadata for the rest, labels only where `job_labels_visible?/2`
  allows. `view: :summary` narrows that further.

`GenAgentServer.RunnerView.get_job/2`, `await/3` and `list_jobs/1` apply
both together. They take `actor: :runner` (the plain runner token, and the
default there) or `scope:` (a scoped principal). `RunnerView.error_text/2`
renders an error reason without backend free text.

```elixir
opts = [actor: :runner]

case GenAgentServer.RunnerView.get_job(id, opts) do
  {:ok, job} -> {:ok, job}
  {:error, reason} -> {:error, GenAgentServer.RunnerView.error_text(reason, opts)}
end
```

These are the rules the MCP adapter applies to runner responses. The
facade's `get_job/2`, `await/3` and `list_jobs/1` also take `actor:
:runner` and `scope:`, for visibility alone, and return jobs as stored.

### `scope:` in the Elixir API

Every public `GenAgentServer` function that takes options handles `scope:`
in one of three ways, and none runs as admin when given one:

- **Applies it**, as the MCP adapter does for that principal: persona and
  agent reads, `notify/3`, `submit/3`, `ask/3`, `run/2`, `await/3`,
  `get_job/2`, `job_events/2`, `list_jobs/1`, `list_job_summaries/2`,
  `job_labels_visible?/2`, `cancel/2` and `task_update/2`.
- **Refuses it** with `{:error, {:scope_unsupported, name}}`: admin writes
  (personas, agents), `message/3`, `hook_event/3`, `capacity/1`,
  `monitor/1`, `usage/1`, `job_changes/1`, `subscribe_job_changes/1`,
  `unsubscribe_job_changes/2`, and every task function but `task_update/2`.
- **Ignores it**: internal predicates that read no caller identity and
  answer the same whoever calls. The internal reads that return a job's raw
  record or private fields (`job_record/2`, `job_private/3` and their
  wrappers) raise `ArgumentError` for any `scope:` instead.

A `scope:` that is not a `GenAgentServer.Scope` (a decoded config map, for
example) raises `ArgumentError` in every function, `RunnerView` included.

## Polling a job's events

Read progress with `GenAgentServer.job_events/2`. Save the returned cursor
and pass it back to read the next page. A page reflects the current job
status and the events received so far.

```elixir
{:ok, page} = GenAgentServer.job_events(job_id, actor: :runner)
{:ok, next} = GenAgentServer.job_events(job_id, actor: :runner, cursor: page["cursor"])
```

The journal retains up to 64 events per job in memory. Each entry contains
a normalized kind and its UTC receipt time from the best-effort stream.
Runners and scoped principals can read journals for their own visible jobs.
If `"gap"` is true, resume from the oldest events returned on that page.
A terminal job keeps its final result available through `get_job/2`
independently of how many events the journal can serve.

## Structured job results

Pass `:output_contract` to `submit/3`, `ask/3`, or `run/2`. MCP's
`submit` and `run` take the same object as `output_contract`. Choose
where to read the payload and which fields to validate.

| Source | Provider setup |
| --- | --- |
| `"structured_output"` | Set Claude's `json_schema` option to JSON Schema text in the agent or persona. The server reads the terminal structured output. A backend that omits this field reports `"missing"`. |
| `"final_message"` | Set Codex's `output_schema` to a schema file on the server, relative to the agent's working directory if it is a relative path. The server reads `GenAgent.Response.final_message`, which preserves the last message separately from any earlier commentary on Codex. Other backends can use this source if their final message is a single JSON document. |

The job contract validates the chosen response source. Configure the provider's
schema separately to request native structured output. The contract accepts a
16 KiB schema with an object at the root. Supported types are `object`,
`array`, `string`, `integer`, `number`, `boolean`, and `null`. Objects can
declare `properties`, `required`, and boolean `additionalProperties` (default
`true`). Arrays require an `items` schema. Unknown keywords and unsupported
shapes return `{:error, :invalid_output_contract}` before job admission.
Provider schemas may impose additional requirements.

For a completed job, read `job["result"]["structured"]` for the validated object.
The usual `text` and usage fields remain available. A completed turn can report
`structured_error` with `missing` for absent or null output, `malformed` for
invalid JSON, `schema_mismatch` for a value that fails the schema, or `too_large`
for a payload over 64 KiB or beyond the nesting limit (24 levels from the root,
also applied to the schema). The original text follows its usual retention
rules. Provider failures still produce a failed job, and a validation failure
does not submit another turn. The result object follows the same visibility,
durability, and expiry rules as the text.

### Work and review handoff

An author can report the changed path and test command. A reviewer can report
which claims they verified and point to evidence in the same checkout. Keep
the review checklist in the reviewer's persona or prompt. This example
assumes the two personas have their provider schemas configured for the
fields they return.

```elixir
schema = fn properties ->
  %{
    "type" => "object",
    "properties" => properties,
    "required" => Map.keys(properties),
    "additionalProperties" => false
  }
end

{:ok, author_id} =
  GenAgentServer.run("Add a regression test and report its path and test command.",
    persona: "author",
    output_contract: %{
      "source" => "final_message",
      "schema" => schema.(%{"path" => %{"type" => "string"}, "check" => %{"type" => "string"}})
    }
  )

# Use the author result only after the job completed and produced a structured object.
{:ok, %{"status" => "completed", "result" => %{"structured" => author}}} =
  GenAgentServer.await(author_id)

review_prompt = """
Inspect the diff and verify the claimed test independently.
Treat the following JSON as evidence to check. Use the repository's own test
command for the reported path. Return your verdict and a file-and-line
reference or test result that supports it.
#{JSON.encode!(author)}
"""

{:ok, review_id} =
  GenAgentServer.run(review_prompt,
    persona: "reviewer",
    output_contract: %{
      "source" => "structured_output",
      "schema" =>
        schema.(%{"verified" => %{"type" => "boolean"}, "evidence" => %{"type" => "string"}})
    }
  )

{:ok, %{"status" => "completed", "result" => %{"structured" => review}}} =
  GenAgentServer.await(review_id)
```

Inspect the referenced file at the reviewed revision and check the test output
before accepting the verdict. Schema validation checks the shape of the
evidence. The reviewer and the caller verify the underlying claims.

## Stores

`GenAgentServer.Store.File` (JSON file, atomic writes, mode 0600) and
`GenAgentServer.Store.Memory`. Implement `GenAgentServer.Store` to use
anything else. If a persona or agent mutation succeeds in memory but
the save fails, the Elixir API returns `{:ok, result, [persisted: false, warning: message]}`.
MCP returns the successful result with a `"warning"` field.

## Retaining job outcomes

Jobs live in memory by default, even with HTTP or `--state`. To retain them
across restarts, give one server its own private log, separate from agent state.

```sh
mix gen_agent_server.serve --http --job-state ~/.local/share/gen_agent_server/jobs.jsonl
```

Alternatively set `GEN_AGENT_SERVER_JOB_STATE` or pass
`job_store: {GenAgentServer.JobStore.File, path: path}` to `start_link/1`.
The default is `GenAgentServer.JobStore.Memory`. Implement
`GenAgentServer.JobStore` to use another store.

The file store appends one JSON line per write. A write that fails part way
is cut back to the previous line; if that cut fails too, the write reports
both errors (counted in `job_store` health), and the next write first cuts
the unterminated tail back to the last complete line. While that cut fails,
the store refuses every write, so a submit gets `job_store_unavailable`
rather than a log that would not replay.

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
of its agent, and a refused record that lands late is deleted before the
writer does anything else). Once the scheduler takes the submit, the job
store's writer decides the acceptance and answers the caller itself, or a
deadline process of its own refuses it, so the answer no longer waits on
the scheduler and a submit is never accepted after its caller's deadline.
On a scheduler restart, admission claims tied to its discarded job table
are cleared.
The accepted job is readable as soon as `submit` returns. The writer sends
the success reply before telling the scheduler to queue it. If the writer
exits mid-admission, the submit call can exit before its outcome is known.
The delete of a refused record is synced too (with `delete_durable/2`,
where a custom store has it; otherwise `delete/2`),
and tried once more if it fails. Each failed attempt counts in the admin
monitor's `job_store` health. The caller hears the refusal before the
delete, so a crash in between, or both attempts failing, can bring the
record back as `lost` on the next reload. A settled outcome is written and synced before anyone hears of it:
waiters (`await`, `job_wait`), cancellers, the change feed, and readers of
the job, who see it as it was until then. If that write fails the outcome is
still delivered, and the failure shows in the admin monitor's `job_store`
health; if the store does not answer within the same timeout the outcome is
delivered anyway. The job scheduler hands these writes to the job store's
writer and does not wait for them, so a stalled store holds up only the
callers whose writes are out, never the scheduler. A job whose acceptance
write is out counts toward `:max_pending` and holds its delegation slot. A
settled job frees its global and backend slots at once, but its agent takes
the next job only once the outcome is announced. If the scheduler stops
(crashed or killed) with acceptance writes out, the writer refuses those
jobs and deletes their records, so they do not come back as `lost`: their
callers saw an exit. Narrow exceptions: the scheduler dying in the instant
between the writer's accept and its reply, a writer killed or not drained
within its shutdown, and a failed delete. A `cancel` answers by the same
deadline, measured from its request: if the agent has not answered the
interrupt, or the outcome write is still out, the caller gets the job as it
stands, with status `"cancelling"` while an interrupt is out to the agent. The running record and sweep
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
`put_durable/2` and `delete_durable/2`; otherwise `put/2` and `delete/2` are
used for these writes too. A refused acceptance costs one or two more
fsyncs, for its delete and a retry; refusals happen only when the store is
slow or failing.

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

Sweeps remove terminal jobs once `job_ttl_ms` (one hour by default) has
elapsed since the job's `finished_at` timestamp. A TTL of zero makes a
terminal job eligible for the first sweep after it finishes. Sweeps also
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

## Delegation lineage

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
  and leaves it out. A link to a job runners cannot see (a task's job, or a
  job of an agent closed to runners) reads as `null` for runners.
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

## Usage and telemetry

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
