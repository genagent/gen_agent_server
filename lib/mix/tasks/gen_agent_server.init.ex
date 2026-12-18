defmodule Mix.Tasks.GenAgentServer.Init do
  use Mix.Task

  @shortdoc "Install the GenAgent runner plugin for Claude Code and Codex"
  @moduledoc """
  Register a checkout-backed plugin through each installed host's CLI.

      mix gen_agent_server.init --dry-run
      mix gen_agent_server.init [--host claude|codex|both]
      mix gen_agent_server.init --connect http://127.0.0.1:4790/mcp --token-file PATH

  The default starts a private stdio server. For a shared loopback service,
  supply the runner token file. Only its absolute path goes into the plugin.
  Run again from the same checkout after upgrades. Restart the clients after
  installation. See the plugins guide for removal and the older Claude marketplace.
  """

  @market "gen-agent-server-local"
  @name "gen-agent-runner"
  @id "#{@name}@#{@market}"
  @marker ".gen-agent-server-init"
  @switches [host: :string, dry_run: :boolean, connect: :string, token_file: :string]

  @impl true
  def run(argv) do
    install(argv, &System.find_executable/1, &System.cmd/2, data_home())
  end

  defp data_home do
    xdg = System.get_env("XDG_DATA_HOME", "")
    if Path.type(xdg) == :absolute, do: xdg, else: Path.expand("~/.local/share")
  end

  @doc false
  def install(argv, find, cmd, data_home) do
    {opts, rest} = OptionParser.parse!(argv, strict: @switches)
    if rest != [], do: Mix.raise("unexpected arguments, see mix help gen_agent_server.init")
    args = server_args(opts[:connect], opts[:token_file])
    root = Path.dirname(Mix.Project.project_file())
    launcher = Path.join(root, "plugin/bin/gen-agent-server")

    unless File.regular?(launcher) and System.find_executable(launcher),
      do:
        Mix.raise("run init from a gen_agent_server checkout with an executable plugin launcher")

    hosts = hosts(opts[:host] || "both", find)

    # Separate roots keep --host updates from changing the other client's
    # marketplace on its next refresh.
    for {host, exe} <- hosts do
      dir = Path.join([data_home, "gen_agent_server", "marketplace", host])
      files = files(host, root, launcher, args)
      check_directory!(dir)
      Mix.shell().info("#{host} plugin in #{dir} using #{launcher} #{Enum.join(args, " ")}")

      if opts[:dry_run] do
        for {path, _} <- files, do: Mix.shell().info("  write #{path}")

        Mix.shell().info(
          "  #{host} plugin marketplace add or refresh, then install or update #{@id}"
        )
      else
        invoke = fn args -> invoke!(cmd, exe, args) end
        commands = registration(host, dir, invoke)
        write_files(dir, files)
        Enum.each(commands, invoke)
        Mix.shell().info("Installed #{@id} for #{host}. Restart the client to load it.")
      end
    end

    :ok
  end

  defp server_args(nil, nil), do: ["--stdio"]

  defp server_args(url, file) when is_binary(url) and is_binary(file) do
    # Keep credentials, query strings and remote endpoints out of the marketplace.
    unless Regex.match?(
             ~r"\Ahttp://(?:127\.0\.0\.1|localhost|\[::1\])(?::[0-9]{1,5})?/mcp\z",
             url
           ) and
             URI.parse(url).port in 1..65_535,
           do: Mix.raise("--connect expects a loopback URL such as http://127.0.0.1:4790/mcp")

    path = Path.expand(file)
    admin = Path.expand("~/.config/gen_agent_server/token")

    if path == admin or same_file?(path, admin),
      do: Mix.raise("refusing the default admin token. Use the server's --runner-token-file path")

    unless File.regular?(path) and File.stat!(path).size > 0,
      do: Mix.raise("start the server first, --token-file must exist and be nonempty")

    Mix.shell().info(
      "Use the runner token file. The plugin gets the access granted by this file."
    )

    ["--connect", url, "--token-file", path]
  end

  defp server_args(_, _), do: Mix.raise("supply --connect and --token-file together")

  defp hosts(requested, find) do
    names =
      case requested do
        "both" -> ["claude", "codex"]
        host when host in ["claude", "codex"] -> [host]
        _ -> Mix.raise("--host must be claude, codex or both")
      end

    found = for name <- names, exe = find.(name), do: {name, exe}

    if found == [],
      do: Mix.raise("no requested plugin host found on PATH (#{Enum.join(names, ", ")})")

    found
  end

  defp files(host, root, launcher, args) do
    skill = "skills/agent-runner/SKILL.md"
    manifest = ".#{host}-plugin/plugin.json"
    read = fn path -> File.read!(Path.join([root, "plugin", path])) end
    source = read.(manifest)
    info = JSON.decode!(source)
    body = read.(skill)

    mcp =
      JSON.encode!(%{
        mcpServers: %{
          agents: %{
            type: "stdio",
            command: launcher,
            args: args,
            env: %{"GEN_AGENT_SERVER_HOME" => root}
          }
        }
      })

    # Both clients key their caches on the complete version string, including
    # build metadata. Invalidate stale commands when the endpoint or checkout moves.
    hash =
      :crypto.hash(:sha256, [source, body, mcp])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    version = info["version"] <> "+local." <> hash
    {catalog, entry} = marketplace(host, info, version)

    [
      {catalog, JSON.encode!(entry)},
      {"plugin/#{manifest}", JSON.encode!(Map.put(info, "version", version))},
      {"plugin/#{skill}", body},
      {"plugin/.mcp.json", mcp}
    ]
  end

  defp marketplace("claude", info, version) do
    entry = %{name: @name, source: "./plugin", version: version, description: info["description"]}
    {".claude-plugin/marketplace.json", %{name: @market, owner: info["author"], plugins: [entry]}}
  end

  defp marketplace("codex", _, _) do
    entry = %{
      name: @name,
      source: %{source: "local", path: "./plugin"},
      policy: %{installation: "AVAILABLE", authentication: "ON_INSTALL"},
      category: "Developer Tools"
    }

    {".agents/plugins/marketplace.json",
     %{name: @market, interface: %{displayName: "GenAgent local"}, plugins: [entry]}}
  end

  defp check_directory!(dir) do
    case File.ls(dir) do
      {:error, :enoent} ->
        :ok

      {:ok, []} ->
        :ok

      {:ok, _} ->
        unless File.read(Path.join(dir, @marker)) == {:ok, @market},
          do: Mix.raise("refusing to overwrite an unmanaged marketplace at #{dir}")

      {:error, reason} ->
        Mix.raise("cannot inspect #{dir} (#{reason})")
    end
  end

  defp write_files(dir, files) do
    for {relative, contents} <- [{@marker, @market} | files] do
      path = Path.join(dir, relative)
      File.mkdir_p!(Path.dirname(path))
      tmp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(8))
      File.write!(tmp, contents, [:exclusive])
      File.rename!(tmp, path)
    end
  end

  defp registration(host, dir, invoke) do
    entries =
      case {host, listing(invoke, ~w(plugin marketplace list --json))} do
        {"claude", entries} when is_list(entries) -> entries
        {"codex", %{"marketplaces" => entries}} when is_list(entries) -> entries
        _ -> Mix.raise("unrecognized #{host} marketplace listing")
      end

    registered =
      case Enum.filter(entries, &(&1["name"] == @market)) do
        [] ->
          false

        [entry] ->
          path =
            if host == "claude" and entry["source"] == "directory",
              do: entry["path"],
              else: entry["root"]

          unless is_binary(path) and same_file?(path, dir),
            do: Mix.raise("#{@market} is already registered elsewhere in #{host}")

          true

        _ ->
          Mix.raise("multiple #{@market} registrations in #{host}")
      end

    commands(host, dir, registered, invoke)
  end

  # A host may canonicalize a path (for example /tmp on macOS).
  defp same_file?(path, other) do
    with {:ok, %{inode: inode, major_device: dev}} <- File.stat(path),
         {:ok, %{inode: ^inode, major_device: ^dev}} <- File.stat(other) do
      true
    else
      _ -> false
    end
  end

  defp commands("codex", dir, registered, _) do
    add = if registered, do: [], else: [["plugin", "marketplace", "add", dir, "--json"]]
    add ++ [~w(plugin add #{@id} --json)]
  end

  defp commands("claude", dir, registered, invoke) do
    plugins = listing(invoke, ~w(plugin list --json))
    unless is_list(plugins), do: Mix.raise("unrecognized claude plugin listing")

    if Enum.any?(plugins, &(&1["id"] == "#{@name}@gen-agent-server" and &1["enabled"])),
      do:
        Mix.raise(
          "disable the original #{@name}@gen-agent-server plugin before installing #{@id}"
        )

    marketplace =
      if registered,
        do: ~w(plugin marketplace update #{@market} --json),
        else: ["plugin", "marketplace", "add", dir, "--scope", "user", "--json"]

    installed = Enum.find(plugins, &(&1["id"] == @id and &1["scope"] == "user"))

    if match?(%{"enabled" => false}, installed),
      do:
        Mix.raise(
          "#{@id} is disabled. To enable it, run claude plugin enable #{@id} --scope user and retry"
        )

    action = if installed, do: "update", else: "install"
    [marketplace, ~w(plugin #{action} #{@id} --scope user --json)]
  end

  defp listing(invoke, args) do
    case JSON.decode(invoke.(args)) do
      {:ok, listing} -> listing
      _ -> Mix.raise("invalid JSON from #{Enum.join(args, " ")}")
    end
  end

  defp invoke!(cmd, exe, args) do
    case cmd.(exe, args) do
      {output, 0} ->
        output

      {_, code} ->
        Mix.raise(
          "#{Path.basename(exe)} #{Enum.join(args, " ")} exited #{code}. Fix the host error and rerun init."
        )
    end
  end
end
