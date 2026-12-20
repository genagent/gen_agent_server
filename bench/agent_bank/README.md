# agent_bank

A bake-off harness: one agent bank interface over two backends, so the CLI
(headless) and TUI ways of running Claude and Codex can be compared on the
same script. It is a standalone Mix project inside gen_agent_server and is
not part of the `gen_agent_server` package.

The bank is a raw system: a flat set of named agents and a few operations.
There is no leader, supervisor agent or orchestration logic. Any agent may
call the operations its capabilities allow.

## Operations

| Operation | Arguments | Returns |
|---|---|---|
| `agent_create` | `name, provider, backend, model, effort, cwd, caps` | `{:ok, name}` |
| `agent_prompt` | `to, text, reply_to_me \\ false` | `{:ok, prompt_id}` |
| `agent_wait` | `prompt_id, timeout_ms` (at most 30 000) | `{:ok, prompt}` or `{:pending, prompt}` |
| `agent_set` | `name, model, effort` | `:ok`, applied from the next turn |
| `agent_status` | `name` | `{:ok, status}` |
| `agent_list` | | `{:ok, [status]}` |
| `agent_stop` | `name` | `:ok` |
| `agent_respond` | `name, request_id, :allow \| :deny` | `:ok` |

- `provider` is `:claude` or `:codex`. `backend` is `:headless` or `:tui`.
- `agent_prompt` never blocks on the turn. Prompts to one agent are answered
  one at a time, in the order they were accepted.
- `agent_wait` is bounded: a timeout over 30 s is refused. A caller that
  needs longer calls it again.
- `agent_respond` answers an approval request. It is an addition to the
  operations in the brief: the approval step of the script needs a way to
  answer.

A prompt record is `%{id, to, from, text, status, reply, error, usage,
queued_at, started_at, first_output_at, ended_at}`. `status` is one of
`:queued`, `:running`, `:awaiting_approval`, `:done`, `:failed`,
`:interrupted`.

An agent status is `%{name, provider, backend, model, effort, state,
session_id, transcript, queue, pending_requests, caps}`. `state` is one of
`:starting`, `:idle`, `:running`, `:awaiting_approval`, `:stopped`,
`:crashed`.

### Capabilities

Set at creation and fixed for the agent's life:

```elixir
caps: %{prompt: ["b", "c"] | "any", create: false, stop: false}
```

Every operation names its caller. The operator (the person or test script)
has every capability. An agent calls the operations through the `bank` MCP
server the bank gives it, and the bank identifies it by a token it put in
that server's environment, never by a name the agent supplies. A call
outside the caller's capabilities returns `{:error, :forbidden}`.
`agent_list`, `agent_status` and `agent_wait` on the caller's own prompts
need no capability.

### Reply as a prompt

`agent_prompt(to: "b", text: ..., reply_to_me: true)` from agent `a`
returns at once. When `b`'s turn ends, the bank prompts `a` with `b`'s
reply, framed as `Reply from b to prompt <id>:`. Neither agent waits on the
other inside a turn, so two agents prompting each other cannot deadlock.

## Turn end

A turn ends when the provider's transcript says so, never at "the last
assistant message" (joshrotenberg/context#17):

| Provider | Closing record | Notes |
|---|---|---|
| Claude TUI | `system` / `turn_duration` | Lands after the Stop hooks |
| Claude headless | process exit, then `system` / `stop_hook_summary` | `claude -p` writes no `turn_duration` (checked on 2.1.353) |
| Codex (both) | `event_msg` / `task_complete` or `turn_aborted` | `task_complete` also closes a failed turn, with `error` set |

The reply is the text of the turn's final assistant message: Claude's
`end_turn` message, Codex's `phase: "final_answer"` message (or
`task_complete.last_agent_message`). Usage is summed from the transcript:
Claude `message.usage` once per message id, Codex `token_count`
`last_token_usage`.

One reader (`AgentBank.Transcript`) parses both providers' files for both
backends.

## Approvals

Both backends answer approvals through a `PermissionRequest` hook, which
fires in `claude -p`, the Claude TUI, `codex exec` and the Codex TUI. The
hook blocks until the bank answers; the agent's state is
`:awaiting_approval` and the request is listed in its status until
`agent_respond` answers it or the turn ends.

`approvals: :ask` (default) surfaces requests. `:deny` answers every
request with deny at once.

## Backends

| | Headless | TUI |
|---|---|---|
| Claude | `claude -p --session-id`, then `--resume <id>` per turn | tmex_agents `TmexAgents.Claude` |
| Codex | `codex exec`, then `codex exec resume <id>` per turn | tmex_agents `TmexAgents.Codex` |
| Between turns | no process | one TUI process per agent in a private tmux server |
| Model and effort change | flags on the next turn | Claude `/model`, `/effort`; Codex restart with resume |

## Bake-off script

Three agents: `a` (Claude), `b` (Claude), `c` (Codex). Run once per backend.

1. Single turn on each agent.
2. Five prompts queued on `a` at once, answered in order.
3. `a` prompts `b` with `reply_to_me: true`; `b`'s reply arrives at `a` as a prompt.
4. `agent_set` on `b` (model, effort) between turns, checked in the transcript.
5. A turn on `a` and on `c` that needs an approval, allowed through `agent_respond`.
6. `c` killed mid-turn, then prompted again: resumes the same session.
7. 30 minutes idle, then a prompt to every agent.

Measured per backend: reply matches the transcript; latency to first
output and to turn end; missed or duplicated replies; recovery after a
kill; tokens per turn from the transcript; backend code size and special
cases.

## Run

```sh
cd bench/agent_bank
mix deps.get
mix test                                   # fakes only
AGENT_BANK_LIVE=1 mix run scripts/bakeoff.exs -- --backend headless
AGENT_BANK_LIVE=1 mix run scripts/bakeoff.exs -- --backend tui
```

Live runs need signed-in `claude` and `codex` on `PATH`, tmux 3.5a+ and
`escript` for the TUI backend, and `python3` for the bank's MCP and hook
client.
