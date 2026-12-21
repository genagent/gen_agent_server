# GenAgentServer

A general agent runner on [GenAgent](https://github.com/genagent/gen_agent).
Use it as a library inside an Elixir application, run it standalone as an
MCP server, or install the [Claude Code and Codex plugins](guides/plugins.md)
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

## Install

Not on Hex yet: depend on this repository by git until the first Hex
release. Add the backends you use.

Current version: 0.7.1 <!-- x-release-please-version -->

```elixir
# mix.exs
{:gen_agent_server, github: "genagent/gen_agent_server"},
{:gen_agent_claude, "~> 0.10.0"},  # whichever backends you use
{:gen_agent_codex, "~> 0.11.2"}
```

Requires Elixir 1.19 or later.

## Quick start

As a library, add the server to your supervision tree and talk to it:

```elixir
{GenAgentServer,
 store: {GenAgentServer.Store.File, path: "priv/agents.json"},
 base: %{"backend" => "claude"},
 personas: %{"reader" => %{"options" => %{"tools" => ["Read", "Grep", "Glob"]}}}}
```

```elixir
{:ok, "rev"} = GenAgentServer.start_agent("rev", persona: "reader")
{:ok, job} = GenAgentServer.ask("rev", "Review lib/foo.ex")         # submit + await
job["result"]["text"]

{:ok, id} = GenAgentServer.run("Find dead code in lib/", persona: "reader")   # subagent
{:ok, job} = GenAgentServer.await(id, 120_000)
```

Standalone, as an MCP server (needs the optional `:snodo` dependency):

```sh
mix gen_agent_server.serve           # stdio, in-memory: one private runner per client
mix gen_agent_server.serve --http    # 127.0.0.1:4790, persistent state, bearer token
```

## Documentation

- [Library](guides/library.md): options, agent processes and restarts,
  backends and resume, labels, stores, job retention, delegation lineage,
  usage and telemetry.
- [Standalone MCP server](guides/mcp-server.md): serving over stdio and
  HTTP, tokens and scoped principals, monitoring, job changes, tasks.
- [Claude Code and Codex plugins](guides/plugins.md): installing the
  `gen-agent-runner` plugin.
- [Layering](docs/LAYERING.md): what belongs in gen_agent, in this
  application, and in user configuration.
- [Changelog](CHANGELOG.md).

Versions up to 0.6.0 were a different, Ensemble-based server. Starting
with 0.7.0 this repository holds the runner described here; the earlier
code is on the `archive/ensemble-server` branch and the
`ensemble-server-final` tag.

## Development

```sh
mix deps.get
mix quality          # the gate CI runs: audit, unused deps, format, compile, credo, tests
mix quality.types    # Dialyzer
mix docs
```

Tests use a deterministic fake backend; no CLI or API calls. `mix quality`
also runs the two loopback HTTP checks of `bin/gas` (`test/gas_watch_test.py`
and `test/gas_hook_test.py`), which need `python3`.

Dependencies come from Hex. To work against a local
[gen_agent](https://github.com/genagent/gen_agent) checkout, set
`GEN_AGENT_PATH` (for example `GEN_AGENT_PATH=../gen_agent mix test`).

See [AGENTS.md](https://github.com/genagent/gen_agent_server/blob/main/AGENTS.md) for layout and conventions.

## License

MIT. See [LICENSE](https://github.com/genagent/gen_agent_server/blob/main/LICENSE).
