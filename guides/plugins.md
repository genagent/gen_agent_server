# Claude Code and Codex plugins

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

## Original Claude Code marketplace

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
