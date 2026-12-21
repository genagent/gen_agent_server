defmodule Mix.Tasks.GenAgentServer.Serve do
  @shortdoc "Run the agent runner as an MCP server (stdio or HTTP)"
  @moduledoc """
  Runs `GenAgentServer` with its MCP tools.

      mix gen_agent_server.serve                 # stdio, in-memory state (one runner per client)
      mix gen_agent_server.serve --http          # HTTP on 127.0.0.1:4790, persistent state, bearer token
      mix gen_agent_server.serve --connect URL   # stdio bridge to a running HTTP server

  ## Options

    * `--stdio` / `--http` — transport (default stdio).
    * `--port N`, `--host IP` — HTTP listener (default 127.0.0.1:4790; N must be
      a fixed port, 0 is refused). Binding
      beyond loopback is refused unless `--allow-remote` is given.
    * `--state PATH` — persist personas/agents to a JSON file. Default for
      `--http`: `~/.local/share/gen_agent_server/state.json`; stdio is in-memory
      unless given.
    * `--job-state PATH` — retain job outcomes in a separate JSON lines file
      (or set `GEN_AGENT_SERVER_JOB_STATE`). Disabled by default.
    * `--task-state PATH` — experimental: enable tasks, kept in a SQLite file
      (or set `GEN_AGENT_SERVER_TASK_STATE`; needs the optional `:exqlite`
      dependency). Disabled by default.
    * `--config PATH` — JSON with `base`, `personas`, `agents` and optional
      `delegation` limits (`max_depth`, `max_children`) and
      `runner_job_visibility` (`"reachable"`, the default, or `"all"`) and
      `mcp.tools` (tool name `allow` and `deny` lists)
      (defaults to the bundled `priv/default_config.json`).
    * `--workdir PATH` — base working directory for agents (default
      `$GEN_AGENT_SERVER_WORKDIR` or the current directory).
    * `--token-file PATH` — bearer token for HTTP (served and bridged). Default
      `~/.config/gen_agent_server/token`, created with mode 0600 when serving.
    * `--principals-file PATH` — scoped principals (also
      `GEN_AGENT_SERVER_PRINCIPALS_FILE`): JSON mapping each principal name to
      `token_file` (created with mode 0600 when missing), `agents`,
      `agent_labels`, `personas` and `session_agent`. Each token is a runner
      narrowed to that scope; see `GenAgentServer.Scope`. Needs an admin token.
    * `--runner-token-file PATH` — also accept a second, restricted bearer
      token for HTTP, created with mode 0600 like the admin one when missing
      (also `GEN_AGENT_SERVER_RUNNER_TOKEN_FILE`). Runner clients can read,
      run, submit, wait, cancel and notify using existing personas and agents,
      but cannot create, update or delete personas or agents. Their `run` must
      name a persona, cannot override the backend and may set only options the
      backend describes and does not mark sensitive, internal or secret. Their
      reads redact those options and show full job details only for jobs a
      runner created. They reach only agents with `runner_access: true` (set by
      an admin; such an agent shares its conversation with everyone who submits
      to it) and the agents of their own runs. The admin token
      (`--token-file`) can do everything. To bridge as a runner, point
      `--token-file` (or `GEN_AGENT_SERVER_TOKEN_FILE`) of the bridge at the
      runner token file. Tokens readable by the same OS user are not a hard
      boundary. stdio mode is always admin.
    * `--allowed-origin ORIGIN` — accept browser requests from ORIGIN (for
      example `http://localhost:3000`; repeatable, none by default). Requests
      with any other `Origin` header get 403. Requests without an `Origin`
      header (CLI clients, the bridge) are unaffected. This is admission
      only; the endpoint answers no CORS preflight. Independently, HTTP
      requests whose `Host` is not the bound address or `localhost` with the
      bound port are refused (DNS rebinding), so reach a non-loopback bind
      through its bound IP.
    * `--no-token` — serve HTTP without authentication (loopback only).
    * `--scrub-env NAME` — also remove NAME from every agent's CLI environment
      (repeatable; also `GEN_AGENT_SERVER_SCRUB_ENV`, comma separated). The
      server's own token variables are always removed.
    * `--connect URL` — bridge stdio to an HTTP server instead of running one.

  Environment fallbacks: `GEN_AGENT_SERVER_URL` (as --connect, used only when
  neither --connect, --http nor --stdio is given),
  `GEN_AGENT_SERVER_STATE`, `GEN_AGENT_SERVER_JOB_STATE`,
  `GEN_AGENT_SERVER_TASK_STATE`, `GEN_AGENT_SERVER_CONFIG`,
  `GEN_AGENT_SERVER_TOKEN_FILE`, `GEN_AGENT_SERVER_WORKDIR`.
  """
  use Mix.Task

  @compile {:no_warn_undefined, GenAgentServer.MCP}

  @switches [
    stdio: :boolean,
    http: :boolean,
    port: :integer,
    host: :string,
    state: :string,
    job_state: :string,
    task_state: :string,
    config: :string,
    workdir: :string,
    token_file: :string,
    runner_token_file: :string,
    principals_file: :string,
    no_token: :boolean,
    connect: :string,
    allow_remote: :boolean,
    scrub_env: :keep,
    allowed_origin: :keep
  ]

  # The default claude_wrapper runner abandons the CLI process when a turn is
  # interrupted or times out, and it keeps editing files. With forcola
  # available, kill the whole process group instead, unless configured.
  defp use_leak_free_claude_runner do
    if Code.ensure_loaded?(ClaudeWrapper.Runner.Forcola) and
         Application.get_env(:claude_wrapper, :runner) == nil,
       do: Application.put_env(:claude_wrapper, :runner, ClaudeWrapper.Runner.Forcola)
  end

  @impl true
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)
    # Precedence: explicit --connect, then explicit --http or --stdio, then the
    # GEN_AGENT_SERVER_URL environment fallback, then stdio.
    {mode, connect} =
      cond do
        opts[:connect] -> {:bridge, opts[:connect]}
        opts[:http] -> {:http, nil}
        opts[:stdio] -> {:stdio, nil}
        url = env("GEN_AGENT_SERVER_URL") -> {:bridge, url}
        true -> {:stdio, nil}
      end

    require_mcp!(mode)
    use_leak_free_claude_runner()

    # stdout is the MCP wire in stdio modes: keep Mix and Logger off it.
    if mode in [:stdio, :bridge] do
      Mix.shell(Mix.Shell.Quiet)
      logs_to_stderr()
    end

    Mix.Task.run("app.start")
    if mode in [:stdio, :bridge], do: logs_to_stderr()

    case mode do
      :bridge ->
        # An absent client token is allowed here. The remote listener enforces its own gate.
        GenAgentServer.MCP.Bridge.run(connect, read_token(token_file(opts), false))

      :stdio ->
        config = server_config(opts)
        runtime = GenAgentServer.MCP.runtime_for_tools(tool_policy(config))
        start_runner(opts, opts[:state] || env("GEN_AGENT_SERVER_STATE"), [], config)
        GenAgentServer.MCP.serve_stdio(runtime, [])

      :http ->
        serve_http(opts)
    end
  end

  # One branch per command-line option.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp require_mcp!(:bridge), do: :ok

  defp require_mcp!(_mode) do
    unless Code.ensure_loaded?(GenAgentServer.MCP) do
      Mix.raise("serving MCP over stdio or HTTP requires the optional :snodo dependency")
    end
  end

  defp serve_http(opts) do
    config = server_config(opts)
    runtime = GenAgentServer.MCP.runtime_for_tools(tool_policy(config))

    state =
      opts[:state] || env("GEN_AGENT_SERVER_STATE") ||
        Path.expand("~/.local/share/gen_agent_server/state.json")

    ip = parse_ip(opts[:host] || "127.0.0.1")

    if not loopback?(ip) and opts[:allow_remote] != true,
      do:
        Mix.raise(
          "refusing to bind #{opts[:host]}: agents can be granted shell access. Pass --allow-remote behind TLS if you mean it."
        )

    if opts[:no_token] && not loopback?(ip),
      do: Mix.raise("--no-token is only allowed on loopback")

    runner_path = opts[:runner_token_file] || env("GEN_AGENT_SERVER_RUNNER_TOKEN_FILE")

    if opts[:no_token] && runner_path,
      do: Mix.raise("--runner-token-file cannot be combined with --no-token")

    token = if opts[:no_token], do: nil, else: read_token(token_file(opts), true)

    runner_token = if runner_path, do: read_token(Path.expand(runner_path), true)

    if runner_token && runner_token == token,
      do: Mix.raise("the runner token must differ from the admin token")

    principals_path = opts[:principals_file] || env("GEN_AGENT_SERVER_PRINCIPALS_FILE")

    if opts[:no_token] && principals_path,
      do: Mix.raise("--principals-file cannot be combined with --no-token")

    principals = if principals_path, do: load_principals(Path.expand(principals_path)), else: []
    tokens = Enum.reject([token, runner_token | Enum.map(principals, &elem(&1, 0))], &is_nil/1)

    if Enum.uniq(tokens) != tokens,
      do: Mix.raise("every token (admin, runner, principals) must differ from the others")

    port = opts[:port] || 4790

    if port not in 1..65_535,
      do:
        Mix.raise(
          "--port must be a fixed port in 1..65535 (0 is not supported: Host is pinned to it)"
        )

    # Agents with `hooks: true` call back here with the runner token: they
    # get the URL and the token file's path, never the token.
    hooks = [
      url: hook_url(ip, port),
      token_file: runner_path && Path.expand(runner_path)
    ]

    {mod, args} =
      GenAgentServer.MCP.http_child_spec(
        runtime,
        ip: ip,
        port: port,
        token: token,
        runner_token: runner_token,
        principals: principals,
        allowed_origins: Keyword.get_values(opts, :allowed_origin)
      )

    start_runner(opts, state, hooks, config)
    {:ok, _} = Supervisor.start_link([{mod, args}], strategy: :one_for_one)

    Mix.shell().info(
      "gen_agent_server: MCP on http://#{opts[:host] || "127.0.0.1"}:#{port}/mcp " <>
        "(state #{state}, auth #{if token, do: "bearer token", else: "none"}#{if runner_token, do: " + runner token", else: ""}#{if principals != [], do: " + #{length(principals)} scoped principal(s)", else: ""})"
    )

    Process.sleep(:infinity)
  end

  # One branch per command-line option.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp start_runner(opts, state_path, hooks, config) do
    workdir = Path.expand(opts[:workdir] || env("GEN_AGENT_SERVER_WORKDIR") || File.cwd!())

    base =
      update_in(
        config["base"] || %{},
        ["options"],
        &Map.put_new(&1 || %{}, "working_dir", workdir)
      )

    store =
      if state_path,
        do: {GenAgentServer.Store.File, path: state_path},
        else: {GenAgentServer.Store.Memory, []}

    job_path = opts[:job_state] || env("GEN_AGENT_SERVER_JOB_STATE")

    if job_path && state_path && Path.expand(job_path) == Path.expand(state_path),
      do: Mix.raise("--job-state and --state must use separate files")

    jobs = if job_path, do: [job_store: {GenAgentServer.JobStore.File, path: job_path}], else: []

    task_path = opts[:task_state] || env("GEN_AGENT_SERVER_TASK_STATE")

    tasks =
      if task_path, do: [task_store: task_store(task_path, [state_path, job_path])], else: []

    {:ok, _} =
      GenAgentServer.start_link(
        jobs ++
          tasks ++
          [
            store: store,
            base: base,
            personas: config["personas"] || %{},
            agents: config["agents"] || %{},
            scrub_env: scrub_env(opts),
            hooks: hooks
          ] ++
          delegation_limits(config["delegation"]) ++
          runner_job_visibility(config["runner_job_visibility"])
      )
  end

  # Optional "runner_job_visibility": "reachable" | "all" in the config file.
  defp runner_job_visibility(nil), do: []
  defp runner_job_visibility("reachable"), do: [runner_job_visibility: :reachable]
  defp runner_job_visibility("all"), do: [runner_job_visibility: :all]

  defp runner_job_visibility(_),
    do: Mix.raise(~s(config runner_job_visibility must be "reachable" or "all"))

  # Optional "delegation": {"max_depth": N, "max_children": N} in the config
  # file. Absent keys leave that limit off.
  defp delegation_limits(nil), do: []

  defp delegation_limits(%{} = limits) do
    case Map.keys(limits) -- ["max_depth", "max_children"] do
      [] -> :ok
      unknown -> Mix.raise("config delegation has unknown key(s): #{Enum.join(unknown, ", ")}")
    end

    for {key, opt} <- [
          {"max_depth", :max_delegation_depth},
          {"max_children", :max_delegation_children}
        ],
        Map.has_key?(limits, key) do
      case limits[key] do
        n when is_integer(n) and n >= 0 -> {opt, n}
        _ -> Mix.raise("config delegation.#{key} must be a non-negative integer")
      end
    end
  end

  defp delegation_limits(_), do: Mix.raise("config delegation must be an object")

  defp task_store(path, others) do
    if Enum.any?(others, &(&1 && Path.expand(&1) == Path.expand(path))),
      do: Mix.raise("--task-state must use its own file")

    unless Code.ensure_loaded?(GenAgentServer.TaskStore.SQLite),
      do: Mix.raise("--task-state needs the optional :exqlite dependency")

    {GenAgentServer.TaskStore.SQLite, path: path}
  end

  defp scrub_env(opts) do
    from_env = String.split(env("GEN_AGENT_SERVER_SCRUB_ENV") || "", ",", trim: true)
    Enum.uniq(from_env ++ Keyword.get_values(opts, :scrub_env))
  end

  defp server_config(opts), do: load_config(opts[:config] || env("GEN_AGENT_SERVER_CONFIG"))

  defp load_config(nil),
    do: load_config(Application.app_dir(:gen_agent_server, "priv/default_config.json"))

  defp load_config(path) do
    # Keep object pairs until the policy path has been checked for duplicates.
    decoder = [object_finish: fn pairs, acc -> {{:object, pairs}, acc} end]

    case JSON.decode(File.read!(path), nil, decoder) do
      {decoded, nil, ""} -> config_value(decoded, [])
      {_, nil, _rest} -> Mix.raise("config #{path} has trailing data")
      {:error, reason} -> Mix.raise("could not decode config #{path}: #{inspect(reason)}")
    end
  end

  defp config_value({:object, pairs}, path) do
    policy_fields =
      case path do
        [] -> ["mcp"]
        ["mcp"] -> ["tools"]
        ["tools", "mcp"] -> ["allow", "deny"]
        _ -> []
      end

    for field <- policy_fields, Enum.count(pairs, &(elem(&1, 0) == field)) > 1 do
      name = [field | path] |> Enum.reverse() |> Enum.join(".")
      Mix.raise("config has duplicate field #{name}")
    end

    Map.new(pairs, fn {key, value} -> {key, config_value(value, [key | path])} end)
  end

  defp config_value(values, path) when is_list(values),
    do: Enum.map(values, &config_value(&1, [:element | path]))

  defp config_value(value, _path), do: value

  defp tool_policy(config) do
    case Map.get(config, "mcp", %{}) do
      mcp when is_map(mcp) ->
        case Map.keys(mcp) -- ["tools"] do
          [] -> Map.get(mcp, "tools", %{})
          unknown -> Mix.raise("config mcp has unknown fields: #{inspect(Enum.sort(unknown))}")
        end

      _ ->
        Mix.raise("config mcp must be an object")
    end
  end

  # {token, scope} per principal in the file. Token values never appear in
  # error messages.
  defp load_principals(path) do
    config =
      case File.read(path) do
        {:ok, body} ->
          case JSON.decode(body) do
            {:ok, %{} = map} -> map
            _ -> Mix.raise("--principals-file #{path} must hold a JSON object")
          end

        {:error, reason} ->
          Mix.raise("could not read --principals-file #{path}: #{reason}")
      end

    for {name, entry} <- Enum.sort(config) do
      file =
        case entry do
          %{"token_file" => f} when is_binary(f) and f != "" -> Path.expand(f)
          _ -> Mix.raise("principal #{inspect(name)} needs a token_file")
        end

      case GenAgentServer.Scope.new(name, Map.delete(entry, "token_file")) do
        {:ok, scope} -> {read_token(file, true), scope}
        {:error, why} -> Mix.raise("principal #{inspect(name)}: #{why}")
      end
    end
  end

  defp token_file(opts),
    do:
      Path.expand(
        opts[:token_file] || env("GEN_AGENT_SERVER_TOKEN_FILE") ||
          "~/.config/gen_agent_server/token"
      )

  defp read_token(path, required?) do
    result =
      case File.read(path) do
        {:ok, contents} ->
          case String.trim(contents) do
            "" -> {:error, :empty_token}
            token -> {:ok, token}
          end

        {:error, :enoent} when required? ->
          create_token(path)

        error ->
          error
      end

    case result do
      {:ok, token} ->
        token

      {:error, :empty_token} when required? ->
        Mix.raise(
          "could not obtain HTTP bearer token from #{path}: file is empty; " <>
            "write a non-empty token or remove the file and restart to generate one"
        )

      {:error, reason} when required? ->
        Mix.raise("could not obtain HTTP bearer token from #{path}: #{reason}")

      {:error, _} ->
        nil
    end
  end

  defp create_token(path) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    tmp =
      path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- File.write(tmp, token),
             :ok <- File.rename(tmp, path) do
          {:ok, token}
        end
      after
        File.rm(tmp)
      end
    end
  end

  defp parse_ip(host) do
    {:ok, ip} = :inet.parse_address(String.to_charlist(host))
    ip
  end

  @doc false
  # The hook callback URL, from the parsed listener address: the Host header
  # urllib derives from it must match the bound address literally enough for
  # the request gate (`--host 127.1` binds 127.0.0.1, so the URL says that).
  def hook_url(ip, port) do
    host = List.to_string(:inet.ntoa(ip))
    host = if tuple_size(ip) == 8, do: "[#{host}]", else: host
    "http://#{host}:#{port}/mcp"
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false

  # Re-add the default handler with its own module and formatter, changing only
  # the device. Updating :type in place does not move output off stdout.
  defp logs_to_stderr do
    with {:ok, cfg} <- :logger.get_handler_config(:default) do
      :ok = :logger.remove_handler(:default)
      cfg = cfg |> Map.drop([:id]) |> Map.put(:config, %{type: :standard_error})
      :ok = :logger.add_handler(:default, cfg.module, cfg)
    end
  end

  defp env(k), do: System.get_env(k)
end
