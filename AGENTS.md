# AGENTS.md

Working instructions for coding agents, and a quick reference for people.

## Project

gen_agent_server is a general agent runner on
[GenAgent](https://github.com/genagent/gen_agent): personas, persistent
named agents, jobs with an explicit lifecycle, `run` for throwaway
subagents, and an optional MCP interface (stdio and HTTP) with admin,
runner and scoped tokens. It is a library: hosts add `GenAgentServer` to
their own supervision tree, or run `mix gen_agent_server.serve`.

It stays free of host-specific and backend-specific logic. Rule-like
behaviour a host might vary (limits, visibility rules) is an option or a
callback, not hard-coded policy. `docs/LAYERING.md` says what belongs in
gen_agent, here, and in user configuration.

## Layout

| Path | What it holds |
|------|---------------|
| `lib/gen_agent_server.ex` | Public facade: options, supervision tree, the Elixir API |
| `lib/gen_agent_server/manager.ex` | Agent specs, launches, incarnations, persona store |
| `lib/gen_agent_server/jobs.ex` | Job scheduler: acceptance, dispatch, settlement, change feed |
| `lib/gen_agent_server/job_store*`, `job_store/` | Job retention: behaviour, writer process, file store |
| `lib/gen_agent_server/store.ex`, `task_store*` | Agent and task stores |
| `lib/gen_agent_server/tasks.ex` | Experimental tasks beside jobs |
| `lib/gen_agent_server/scope.ex`, `labels.ex` | Scoped principals and agent labels |
| `lib/gen_agent_server/backends.ex` | Backend registry and option conversion |
| `lib/gen_agent_server/public_error.ex` | Error text safe to show runners |
| `lib/gen_agent_server/hooks.ex` | Experimental provider hooks (agent messages) |
| `lib/gen_agent_server/mcp.ex`, `mcp/` | MCP tools, schemas, HTTP bridge, references (optional `snodo`) |
| `lib/mix/tasks/` | `mix gen_agent_server.serve` and `mix gen_agent_server.init` |
| `bin/gas` | Shell client and provider hook command |
| `priv/default_config.json` | Bundled personas and base options for `serve` |
| `plugin/`, `.claude-plugin/` | Claude Code and Codex plugin (`gen-agent-runner`) |
| `guides/` | Library, MCP server and plugin guides (ExDoc extras) |
| `test/` | ExUnit suite on a deterministic fake backend, plus `gas_*_test.py` |

## Setup

Elixir 1.19+ on OTP 27+ (CI: 1.19/27 and 1.20/29). This deviates from
the project standard's 1.18 floor on purpose: gen_agent 0.16 (and
gen_agent_claude, gen_agent_codex and codex_wrapper) require
`elixir: "~> 1.19"`, so this package cannot build on 1.18. Lower the floor
when gen_agent does. `mix deps.get`. Set `GEN_AGENT_PATH` to a
gen_agent checkout to build against its sources. CI builds the optional
Forcola dependency from source (`FORCOLA_BUILD=1`), which needs Rust.

## Gates

Run before every push. CI runs the same commands.

    mix quality          # hex.audit, unused deps, format, compile -Werror,
                         # credo --strict, tests -Werror, bin/gas contract checks
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors
    mix hex.build --unpack --output /tmp/pkg

The bin/gas contract checks (`mix gas.contract`) are
`python3 -I test/gas_watch_test.py` and `python3 -I test/gas_hook_test.py`.

Workflow changes also pass actionlint and zizmor (`workflow-lint.yml`). Pin
actions by full commit SHA with a `# vX` comment.

## Conventions

- Conventional Commits for commits, PR titles and branch names
  (release-please reads them).
- No AI attribution lines in commits or PRs.
- A user-visible change updates the README or the matching guide in the
  same PR.
- An MCP tool change keeps the tool's output schema in `mcp/schemas.ex` and
  the runner skill in `plugin/skills` in step.
- Runner-facing errors go through `GenAgentServer.PublicError`; backend
  text never reaches a runner.

## Releasing

release-please (`release-please.yml`) opens a release PR from the
Conventional Commits on `main` and writes `CHANGELOG.md`, the version in
`mix.exs` and the version line in the README. Do not edit the changelog
by hand. Merging the release PR tags the release (`vX.Y.Z`). Publishing to
Hex waits for Josh: there is no publish job, and no Hex release until
milestone M2. Until then hosts depend on this repository by git.
