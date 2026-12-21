defmodule GenAgentServer.ServeTest do
  use ExUnit.Case
  alias GenAgentServer.MCP.HTTPPost
  alias Mix.Tasks.GenAgentServer.Serve
  alias Snodo.Transport.StreamableHTTP.Server

  @init ~s({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}})

  @env_vars ~w(GEN_AGENT_SERVER_URL GEN_AGENT_SERVER_TOKEN GEN_AGENT_SERVER_TOKEN_FILE
               GEN_AGENT_SERVER_RUNNER_TOKEN GEN_AGENT_SERVER_RUNNER_TOKEN_FILE
               GEN_AGENT_SERVER_PRINCIPALS_FILE
               GEN_AGENT_SERVER_STATE GEN_AGENT_SERVER_JOB_STATE GEN_AGENT_SERVER_TASK_STATE GEN_AGENT_SERVER_CONFIG GEN_AGENT_SERVER_WORKDIR
               GEN_AGENT_SERVER_SCRUB_ENV)

  # The shell may export these (the plugin docs say to); the tests must not
  # depend on them.
  setup do
    saved = for k <- @env_vars, do: {k, System.get_env(k)}
    Enum.each(@env_vars, &System.delete_env/1)

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)
  end

  @tag :tmp_dir
  test "--job-state takes precedence over the environment", %{tmp_dir: dir} do
    path = Path.join(dir, "jobs")
    other = Path.join(dir, "unused")
    System.put_env("GEN_AGENT_SERVER_JOB_STATE", other)
    serve(dir, dir, ["--no-token", "--job-state", path])
    assert File.regular?(path)
    refute File.exists?(other)
    assert GenAgentServer.monitor()["job_store"]["kind"] == "file"
  end

  @tag :tmp_dir
  test "--task-state enables tasks in a SQLite file", %{tmp_dir: dir} do
    path = Path.join(dir, "tasks.db")
    serve(dir, dir, ["--no-token", "--task-state", path])
    assert File.regular?(path)
    assert {:ok, []} = GenAgentServer.task_list()
  end

  @tag :tmp_dir
  test "GEN_AGENT_SERVER_TASK_STATE enables tasks", %{tmp_dir: dir} do
    path = Path.join(dir, "tasks.db")
    System.put_env("GEN_AGENT_SERVER_TASK_STATE", path)
    serve(dir, dir, ["--no-token"])
    assert File.regular?(path)
    assert {:ok, []} = GenAgentServer.task_list()
  end

  @tag :tmp_dir
  test "--task-state refuses the agent state file", %{tmp_dir: dir} do
    assert_raise Mix.Error, ~r/--task-state must use its own file/, fn ->
      # HTTP mode: stdio would leave the shell quiet and logs on stderr.
      Serve.run([
        "--http",
        "--no-token",
        "--state",
        Path.join(dir, "state"),
        "--task-state",
        Path.join(dir, "state")
      ])
    end
  end

  @tag :tmp_dir
  test "GEN_AGENT_SERVER_JOB_STATE enables retention", %{tmp_dir: dir} do
    path = Path.join(dir, "jobs")
    System.put_env("GEN_AGENT_SERVER_JOB_STATE", path)
    serve(dir, dir, ["--no-token"])
    assert File.regular?(path)
  end

  @tag :tmp_dir
  test "an explicit --http wins over GEN_AGENT_SERVER_URL", %{tmp_dir: dir} do
    System.put_env("GEN_AGENT_SERVER_URL", "http://127.0.0.1:1/mcp")

    # Bridge mode would try the dead URL; --http reaches the HTTP-only token check.
    assert_raise Mix.Error, ~r/could not obtain HTTP bearer token/, fn ->
      Serve.run([
        "--http",
        "--port",
        "65536",
        "--state",
        Path.join(dir, "state"),
        "--token-file",
        dir
      ])
    end
  end

  @tag :tmp_dir
  test "HTTP serving rejects unreadable and blank token files", %{tmp_dir: dir} do
    blank = Path.join(dir, "blank")
    File.write!(blank, " \n")

    for path <- [dir, blank, Path.join(blank, "token")] do
      error =
        assert_raise Mix.Error, ~r/could not obtain HTTP bearer token/, fn ->
          Serve.run([
            "--http",
            "--port",
            "65536",
            "--state",
            Path.join(dir, "state"),
            "--token-file",
            path
          ])
        end

      assert error.message =~ path
      if path == blank, do: assert(error.message =~ "remove the file and restart")
    end
  end

  @tag :tmp_dir
  test "allow-remote cannot waive authentication", %{tmp_dir: dir} do
    assert_raise Mix.Error, ~r/--no-token is only allowed on loopback/, fn ->
      Serve.run([
        "--http",
        "--host",
        "0.0.0.0",
        "--allow-remote",
        "--no-token",
        "--port",
        "65536",
        "--token-file",
        Path.join(dir, "unused-token"),
        "--state",
        Path.join(dir, "state")
      ])
    end
  end

  @tag :tmp_dir
  test "loopback HTTP can explicitly disable authentication", %{tmp_dir: dir} do
    url = serve(dir, dir, ["--no-token"])
    assert {:ok, 200, _, _} = initialize(url)
  end

  @tag :tmp_dir
  test "HTTP config filters both token roles and keeps authorization on enabled tools", %{
    tmp_dir: dir
  } do
    admin = Path.join(dir, "admin")
    runner = Path.join(dir, "runner")
    config = %{"mcp" => %{"tools" => %{"allow" => ~w(persona_list persona_put)}}}
    url = serve(dir, admin, ["--runner-token-file", runner], config)

    clients =
      for path <- [admin, runner] do
        headers = [{"authorization", "Bearer " <> File.read!(path)}]
        assert {:ok, client} = Snodo.Client.connect({:http, url}, headers: headers)
        assert {:ok, tools} = Snodo.Client.list_tools(client)
        assert Enum.map(tools, & &1["name"]) == ~w(persona_list persona_put)

        assert {:error, %Snodo.Error{message: "Unknown tool: run"}} =
                 Snodo.Client.call_tool(client, "run", %{})

        client
      end

    [admin_client, runner_client] = clients
    args = %{"persona" => "reviewer", "backend" => "claude", "options" => %{}}

    assert {:ok, %{"isError" => true}} =
             Snodo.Client.call_tool(runner_client, "persona_put", args)

    assert {:ok, %{"isError" => false}} =
             Snodo.Client.call_tool(admin_client, "persona_put", args)

    Enum.each(clients, &Snodo.Client.close/1)
  end

  @tag :tmp_dir
  test "stdio config applies a deny list to discovery and dispatch", %{tmp_dir: dir} do
    config = Path.join(dir, "stdio.json")
    File.write!(config, JSON.encode!(%{"mcp" => %{"tools" => %{"deny" => ["run"]}}}))

    target =
      {:stdio, System.find_executable("mix"),
       ["gen_agent_server.serve", "--stdio", "--config", config]}

    assert {:ok, client} =
             Snodo.Client.connect(target, env: [{"MIX_ENV", "test"}, {"ERL_FLAGS", "+S 2:2"}])

    try do
      assert {:ok, tools} = Snodo.Client.list_tools(client)
      names = Enum.map(tools, & &1["name"])
      assert "persona_list" in names
      refute "run" in names

      assert {:error, %Snodo.Error{message: "Unknown tool: run"}} =
               Snodo.Client.call_tool(client, "run", %{})
    after
      Snodo.Client.close(client)
    end
  end

  @tag :tmp_dir
  test "an invalid MCP policy prevents HTTP startup", %{tmp_dir: dir} do
    path = Path.join(dir, "invalid.json")
    token = Path.join(dir, "token")
    File.write!(path, JSON.encode!(%{"mcp" => %{"tool" => %{"allow" => []}}}))

    assert_raise Mix.Error, ~r/config mcp has unknown fields.*tool/, fn ->
      Serve.run(["--http", "--no-token", "--config", path])
    end

    File.write!(path, JSON.encode!(%{"mcp" => %{"tools" => %{"allow" => ["missing"]}}}))

    assert_raise ArgumentError, ~r/mcp.tools.allow has unknown tool names.*missing/, fn ->
      Serve.run(["--http", "--token-file", token, "--config", path])
    end

    refute File.exists?(token)
    refute Process.whereis(GenAgentServer)
  end

  @tag :tmp_dir
  test "duplicate tool-policy fields fail before a listener or credentials are created", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "duplicate.json")
    token = Path.join(dir, "token")

    for {body, field} <- [
          {~s({"mcp":{},"mcp":{"tools":{"allow":[]}}}), "mcp"},
          {~s({"mcp":{"tools":{},"tools":{"allow":[]}}}), "mcp.tools"},
          {~s({"mcp":{"tools":{"allow":["run"],"allow":[]}}}), "mcp.tools.allow"},
          {~s({"mcp":{"tools":{"deny":[],"deny":["run"]}}}), "mcp.tools.deny"}
        ] do
      File.write!(path, body)

      assert_raise Mix.Error, "config has duplicate field #{field}", fn ->
        Serve.run(["--http", "--token-file", token, "--config", path])
      end
    end

    refute File.exists?(token)
    refute Process.whereis(GenAgentServer)
  end

  @tag :tmp_dir
  test "first HTTP start creates a private token and authenticates with it", %{tmp_dir: dir} do
    path = Path.join([dir, "private", "token"])
    url = serve(dir, path, [])

    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    assert File.ls!(Path.dirname(path)) == ["token"]
    token = File.read!(path)
    assert {:ok, <<_::256>>} = Base.url_decode64(token, padding: false)
    assert {:ok, 401, _, _} = initialize(url)
    assert {:ok, 200, _, _} = initialize(url, [{"authorization", "Bearer " <> token}])
  end

  @tag :tmp_dir
  test "--runner-token-file creates a second private token that also authenticates", %{
    tmp_dir: dir
  } do
    admin = Path.join(dir, "admin")
    runner = Path.join([dir, "r", "runner"])
    url = serve(dir, admin, ["--runner-token-file", runner])

    assert {:ok, %{mode: mode}} = File.stat(runner)
    assert Bitwise.band(mode, 0o777) == 0o600
    refute File.read!(runner) == File.read!(admin)

    assert {:ok, 200, _, _} =
             initialize(url, [{"authorization", "Bearer " <> File.read!(runner)}])

    assert {:ok, 200, _, _} = initialize(url, [{"authorization", "Bearer " <> File.read!(admin)}])
    assert {:ok, 401, _, _} = initialize(url)

    # Hooks agents' hook command names this server's URL and the runner token
    # file's path, never the token.
    assert {:ok, "hooked"} =
             GenAgentServer.start_agent("hooked",
               backend: "claude",
               runner_access: true,
               options: %{"hooks" => true}
             )

    %GenAgent.Backends.Claude{opts: opts} =
      :gen_statem.call(GenAgent.whereis("hooked"), :get_backend_session)

    [%{"hooks" => [%{"command" => command}]}] =
      JSON.decode!(opts[:settings])["hooks"]["PostToolUse"]

    assert command =~
             ~r/ hook --agent 'hooked' --generation '[0-9a-f]{16}' --url '#{Regex.escape(url)}' --token-file '#{Regex.escape(runner)}'\z/

    refute inspect(opts) =~ File.read!(runner)
    :ok = GenAgentServer.stop_agent("hooked")
  end

  @tag :tmp_dir
  test "the hook URL names the parsed listener address, which the request gate accepts", %{
    tmp_dir: dir
  } do
    admin = Path.join(dir, "admin")
    runner = Path.join(dir, "runner")
    url = serve(dir, admin, ["--host", "127.1", "--runner-token-file", runner])

    assert {:ok, "hooked"} =
             GenAgentServer.start_agent("hooked",
               backend: "claude",
               runner_access: true,
               options: %{"hooks" => true}
             )

    %GenAgent.Backends.Claude{opts: opts} =
      :gen_statem.call(GenAgent.whereis("hooked"), :get_backend_session)

    [%{"hooks" => [%{"command" => command}]}] =
      JSON.decode!(opts[:settings])["hooks"]["PostToolUse"]

    [_, hook_url] = Regex.run(~r/ --url '([^']+)'/, command)
    assert url =~ ~r{\Ahttp://127\.0\.0\.1:\d+/mcp\z}
    assert hook_url == url

    assert {:ok, 200, _, _} =
             initialize(hook_url, [{"authorization", "Bearer " <> File.read!(runner)}])

    :ok = GenAgentServer.stop_agent("hooked")
  end

  test "hook_url renders the address canonically, with brackets for IPv6" do
    assert Serve.hook_url({127, 0, 0, 1}, 4790) == "http://127.0.0.1:4790/mcp"
    assert Serve.hook_url({0, 0, 0, 0, 0, 0, 0, 1}, 4790) == "http://[::1]:4790/mcp"
    assert Serve.hook_url({0xFD00, 0, 0, 0, 0, 0, 0, 0x10}, 80) == "http://[fd00::10]:80/mcp"
  end

  @tag :tmp_dir
  test "--allowed-origin is repeatable and wired to the listener", %{tmp_dir: dir} do
    url =
      serve(dir, dir, [
        "--no-token",
        "--allowed-origin",
        "http://one.example",
        "--allowed-origin",
        "http://two.example:8080"
      ])

    origin = fn o -> initialize(url, [{"origin", o}]) end
    assert {:ok, 200, _, _} = origin.("http://one.example")
    assert {:ok, 200, _, _} = origin.("http://two.example:8080")
    assert {:ok, 403, _, _} = origin.("http://three.example")
    assert {:ok, 200, _, _} = initialize(url)
  end

  @tag :tmp_dir
  test "the runner token must differ from the admin token and needs auth", %{tmp_dir: dir} do
    same = Path.join(dir, "same")
    File.write!(same, "one-token")

    for args <- [
          ["--token-file", same, "--runner-token-file", same],
          ["--no-token", "--runner-token-file", Path.join(dir, "r")]
        ] do
      assert_raise Mix.Error, ~r/runner token|runner-token-file/, fn ->
        Serve.run(["--http", "--port", "0", "--state", Path.join(dir, "s")] ++ args)
      end
    end
  end

  @tag :tmp_dir
  test "a bad principals file is refused", %{tmp_dir: dir} do
    file = Path.join(dir, "principals.json")
    token = Path.join(dir, "token")

    for bad <- [
          ~s([]),
          ~s({"a": {}}),
          ~s({"a": {"token_file": "#{Path.join(dir, "a")}", "agent": ["x"]}}),
          ~s({"Bad": {"token_file": "#{Path.join(dir, "b")}"}})
        ] do
      File.write!(file, bad)

      assert_raise Mix.Error, ~r/principal/, fn ->
        Serve.run([
          "--http",
          "--port",
          "4790",
          "--state",
          Path.join(dir, "s"),
          "--token-file",
          token,
          "--principals-file",
          file
        ])
      end
    end

    File.write!(file, ~s({"a": {"token_file": "#{Path.join(dir, "a")}"}}))

    assert_raise Mix.Error, ~r/no-token/, fn ->
      Serve.run(["--http", "--port", "4790", "--no-token", "--principals-file", file])
    end

    # A principal token equal to the admin token is refused.
    File.write!(Path.join(dir, "same"), "one-token")
    File.write!(file, ~s({"a": {"token_file": "#{Path.join(dir, "same")}"}}))

    assert_raise Mix.Error, ~r/must differ/, fn ->
      Serve.run([
        "--http",
        "--port",
        "4790",
        "--state",
        Path.join(dir, "s"),
        "--token-file",
        Path.join(dir, "same"),
        "--principals-file",
        file
      ])
    end
  end

  @tag :tmp_dir
  test "invalid delegation limits in the config are refused", %{tmp_dir: dir} do
    for bad <- [
          ~s({"delegation": {"max_depth": -1}}),
          ~s({"delegation": {"max_children": "2"}}),
          ~s({"delegation": 3}),
          ~s({"delegation": {"max_child": 2}})
        ] do
      cfg = Path.join(dir, "config.json")
      File.write!(cfg, bad)

      assert_raise Mix.Error, ~r/delegation/, fn ->
        Serve.run(["--config", cfg, "--state", Path.join(dir, "s"), "--no-token"])
      end
    end
  end

  @tag :tmp_dir
  test "an invalid runner_job_visibility in the config is refused", %{tmp_dir: dir} do
    for bad <- [~s({"runner_job_visibility": "some"}), ~s({"runner_job_visibility": true})] do
      cfg = Path.join(dir, "config.json")
      File.write!(cfg, bad)

      assert_raise Mix.Error, ~r/runner_job_visibility/, fn ->
        Serve.run(["--config", cfg, "--state", Path.join(dir, "s"), "--no-token"])
      end
    end
  end

  defp serve(dir, token, extra, config \\ %{}) do
    cfg = Path.join(dir, "config.json")
    File.write!(cfg, JSON.encode!(config))

    args =
      [
        "--http",
        "--port",
        Integer.to_string(GenAgentServer.TestLoopback.port()),
        "--config",
        cfg,
        "--state",
        Path.join(dir, "state"),
        "--token-file",
        token
      ] ++ extra

    # The server is linked to the task but stops after it: closing a task store
    # takes long enough that the next test could find the name still taken.
    on_exit(&await_server_exit/0)
    task = start_supervised!({Task, fn -> Serve.run(args) end})
    listener_url(task, 100)
  end

  defp await_server_exit do
    if pid = Process.whereis(GenAgentServer) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 30_000
    end
  end

  defp listener_url(task, retries) do
    assert {:links, links} = Process.info(task, :links)

    listener =
      Enum.find_value(links, fn supervisor ->
        Enum.find_value(Supervisor.which_children(supervisor), fn
          {Server, pid, _, _} -> pid
          _ -> nil
        end)
      end)

    cond do
      listener ->
        Server.url(listener)

      retries == 0 ->
        flunk("HTTP listener did not start")

      true ->
        Process.sleep(20)
        listener_url(task, retries - 1)
    end
  end

  defp initialize(url, headers \\ []) do
    HTTPPost.post(url, [{"accept", "application/json, text/event-stream"} | headers], @init, 2000)
  end
end
