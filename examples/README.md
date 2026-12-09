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

- Jobs are kept in memory. Restarting the server loses every job result, so
  save review texts first.
- A running agent keeps the persona it started with. After a `persona_put`,
  call `agent_update` on agents that should pick it up.
- gen_agent's default per-turn watchdog is 10 minutes. The implementer
  personas set `watchdog_ms` to 30 minutes. Give reviewers more if they need
  it.
- Without a working OS sandbox (Codex's bwrap fails in some containers), the
  Codex personas need `"sandbox": "danger-full-access"`. Use that only in
  disposable worktrees.
