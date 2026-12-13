# Examples

## Cross-provider review (`cross-review.json`)

One model family implements a change and another reviews it. The config adds
four personas to the bundled ones:

| Persona | Backend | Role |
|---|---|---|
| `claude-impl` | Claude | Edits code, runs `mix`, commits on its branch (accept-edits, $3 cap, 30-minute turns) |
| `claude-review` | Claude | Reads code and diffs and runs `mix test`; no edit tools |
| `codex-impl` | Codex | Edits and runs commands (workspace-write sandbox, 30-minute turns) |
| `codex-review` | Codex | Reads code and diffs (read-only sandbox) |

The system prompts assume an Elixir project. Edit them for other stacks.

```sh
mix gen_agent_server.serve --http --config examples/cross-review.json
```

A config seeds personas. Saved state wins over it, so a persona you've already
changed with `persona_put` keeps your version. `--config` replaces the bundled
`priv/default_config.json`, which is why this file repeats its base options and
personas. A test keeps those copies identical.

### Workflow

These calls use `bin/gas`, a small client for the HTTP server. It reads
`GEN_AGENT_SERVER_URL` and `GEN_AGENT_SERVER_TOKEN_FILE`; persona and agent
management needs the admin token.

1. Make a git worktree for the change, and start a persistent implementer in
   it:

   ```sh
   bin/gas agent_start '{"agent":"impl-123","persona":"claude-impl","options":{"working_dir":"/abs/path/to/worktree"}}'
   bin/gas submit '{"agent":"impl-123","prompt":"Implement issue 123: ...","wait_seconds":0}'
   bin/gas job_wait '{"job_id":"job_...","wait_seconds":600}'
   ```

   Use the `job.id` from the `submit` response. `wait_seconds` is at most
   600, so call `job_wait` again until the job's status is final.

2. Review with the other family, on a detached worktree of the implementer's
   commit, so the review never runs in the implementer's checkout.
   `codex-review`'s read-only sandbox is what keeps it from writing; with the
   `danger-full-access` fallback below, only the prompt does.

   ```sh
   bin/gas run '{"persona":"codex-review","prompt":"Review git diff origin/main...HEAD in /abs/path/to/review-worktree. Report real defects with file:line and a failing scenario.","options":{"working_dir":"/abs/path/to/review-worktree"},"wait_seconds":600}'
   ```

   If the job isn't final after 600 seconds, `job_wait` on its id as in
   step 1.

3. Send the findings back to the same implementer with `submit`. It keeps its
   conversation, so it can fix them with the context it already has. Repeat
   the review until it's clean.

4. Run the tests yourself before merging. Treat agent reports as claims to
   check.

### Things to know

- Jobs are kept in memory by default. Save reviews before restarting or use
  `--job-state PATH`. Inspect the checkout before resubmitting lost jobs.
- A running agent keeps the persona it started with. After a `persona_put`,
  call `agent_update` on agents that should pick it up.
- gen_agent's default per-turn watchdog is 10 minutes. The implementer
  personas set `watchdog_ms` to 30 minutes. Give reviewers more if they need
  it.
- Without a working OS sandbox (Codex's bwrap fails in some containers), the
  Codex personas need `"sandbox": "danger-full-access"`. Use that only in
  disposable worktrees.

## Two-client HTTP smoke test

From the repository root, run:

```sh
mix test test/two_client_test.exs
```

The test uses two MCP clients over IPv4 loopback, separate temporary admin
and runner tokens, a temporary JSON state file, and the in-process
`FakeBackend`. It needs no provider CLI, account, or credentials. It cancels a
queued turn while the author has another job marked running, reconnects to
read that job, and collects the result. It then restarts the listener and
runner with the same state, checks that the old jobs are gone, and continues
the author's conversation with the same backend session ID.

### Opt in to a local two-client workflow

These steps use configured Codex and Claude providers. Run the commands
from the gen_agent_server repository root. Use a trusted project with an
existing author worktree on a writable branch and a separate review
worktree path. Start the review worktree at the base commit.

```sh
git -C /abs/path/to/trusted-project worktree add --detach /abs/path/to/review-worktree BASE_COMMIT
```

In the server terminal, use a fresh private directory and an unused
loopback port (4791 below). Wait for this server to announce its listener
before starting either client. If the port is in use, choose another one
and update the URL in both clients.

```sh
private_dir=$(mktemp -d "${TMPDIR:-/tmp}/gas-two-client.XXXXXX")
chmod 700 "$private_dir"
printf '%s\n' "$private_dir"
mix gen_agent_server.serve --http --host 127.0.0.1 --port 4791 \
  --config examples/two-client.json --workdir /abs/path/to/review-worktree \
  --state "$private_dir/state.json" --token-file "$private_dir/admin.token" \
  --runner-token-file "$private_dir/runner.token"
```

The fresh state starts with only the two read-only personas in
[`two-client.json`](two-client.json). Codex uses its read-only sandbox and
ignores user config. Claude uses full hermetic mode with only Read, Grep,
and Glob. The server sets the review worktree because runners cannot
override `working_dir`.

The server creates separate 0600 token files. Use the printed absolute
directory in the client commands. Give the second client only the runner
token and keep the admin token and state file private. Clients running as
the same OS user can read files owned by that user.

```sh
# Admin terminal
private_dir=/abs/path/to/private-dir
admin() {
  GEN_AGENT_SERVER_URL=http://127.0.0.1:4791/mcp \
    GEN_AGENT_SERVER_TOKEN_FILE="$private_dir/admin.token" bin/gas "$@"
}

# Restricted terminal (use the path to its copy of the runner token)
runner() {
  GEN_AGENT_SERVER_URL=http://127.0.0.1:4791/mcp \
    GEN_AGENT_SERVER_TOKEN_FILE=/abs/path/to/runner.token bin/gas "$@"
}
```

The admin starts and submits to a named Codex author. Its workspace-write
sandbox and working directory are per-agent options. By default
`runner_access` is false, so the author is available only to the admin.
Give each concurrent author its own name and worktree.

```sh
admin agent_start '{"agent":"author-152","backend":"codex","options":{"working_dir":"/abs/path/to/author-worktree","sandbox":"workspace-write","ignore_user_config":true}}'
admin submit '{"agent":"author-152","prompt":"Implement the agreed change for issue 152.","wait_seconds":0}'
admin job_wait '{"job_id":"job_...","wait_seconds":60}'
```

Save the ID from `job.id`. When implementation is ready, commit it and
pin the resulting commit in the review worktree. Generate the diff yourself
and give the restricted client a copy you have checked for secrets.

```sh
git -C /abs/path/to/review-worktree switch --detach HEAD_COMMIT
git -C /abs/path/to/review-worktree diff --no-ext-diff --no-textconv --no-color BASE_COMMIT HEAD_COMMIT > "$private_dir/review.patch"
```

The restricted client launches the Claude persona with its copy of the
patch as prompt data. Claude can inspect the pinned checkout with its
read tools. Save the review to a private path.

```sh
runner run '{"persona":"claude-review","wait_seconds":0}' --file prompt=/abs/path/to/review.patch
runner job_wait '{"job_id":"job_...","wait_seconds":60}' > /abs/path/to/private-review.json
```

Use the review job ID from `run` and repeat `job_wait` until the review
completes. Give the admin the review JSON to save as
`$private_dir/review.json`. Extract and inspect the review text, then
submit accepted findings to the same author.

```sh
jq -er '.job | select(.status == "completed") | .result.text | strings' "$private_dir/review.json" > "$private_dir/findings.txt"
# Inspect findings.txt before submitting.
admin submit '{"agent":"author-152","wait_seconds":0}' --file "prompt=$private_dir/findings.txt"
```

After reconnecting to the same server, use the saved job ID with `job_get`
or `job_wait`. Reads leave results available while the server retains them.
The admin can read full results for runner jobs. Runners see only metadata
for admin jobs. An admin can cancel any job. A runner can cancel pending or
running work only on agents it can reach, even if another client submitted
the job. For example, `admin job_cancel '{"job_id":"job_..."}'` removes a
queued job or attempts to interrupt a running one. Edits already made remain
in the worktree.

Save any results you need before stopping the server with Ctrl-C. To resume
the author, keep the state file, token files, and worktrees, rerun the same
server command, and submit to the same name. Resume depends on the backend
still having the stored session. Job IDs and results disappear on restart,
and `agent_stop` deletes the saved agent definition.

For final teardown, close the clients and stop the server. After saving
any needed results and changes, delete the private directory, any copied
runner token, and the temporary patch and review files. Use
`git worktree remove` for disposable worktrees.
