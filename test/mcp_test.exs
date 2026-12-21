defmodule GenAgentServer.MCPTest do
  use ExUnit.Case, async: false

  defmodule DispatchObserver do
    def handle_event([:snodo, :server, :dispatch, :start], _, %{method: "tools/call"}, observer) do
      send(observer, {:dispatch_started, self()})

      receive do
        :start_wait ->
          send(observer, {:wait_started, self(), System.monotonic_time(:millisecond)})
      end
    end

    def handle_event([:snodo, :server, :dispatch, :stop], _, %{method: "tools/call"}, observer) do
      send(observer, {:wait_finished, self(), System.monotonic_time(:millisecond)})
    end

    def handle_event(_, _, _, _), do: :ok
  end

  setup context do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    path = if context[:tmp_dir], do: Path.join(context.tmp_dir, "state.json")

    store =
      if path,
        do: {GenAgentServer.Store.File, path: path},
        else: {GenAgentServer.Store.Memory, []}

    start_supervised!(
      {GenAgentServer,
       store: store,
       backends: %{
         "fake" => %{
           module: GenAgentServer.FakeBackend,
           atom_values: ["mode"],
           reserved: ["delay_ms"]
         }
       },
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{"tagger" => %{"description" => "tags", "options" => %{"persona_tag" => "T"}}}}
    )

    {:ok, client} = Snodo.Client.direct(GenAgentServer.MCP.runtime())
    {:ok, c: client, path: path}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
  end

  test "tool catalog", %{c: c} do
    {:ok, tools} = Snodo.Client.list_tools(c)
    names = Enum.map(tools, & &1["name"]) |> Enum.sort()

    assert names ==
             ~w(agent_delete agent_get agent_list agent_message agent_notify agent_start agent_stop agent_update
                       backends_list history_list hook_event job_cancel job_changes job_events job_get job_list job_wait job_wait_many monitor options_reference
                       persona_delete persona_get persona_list persona_put run submit task_changes task_close
                       task_get task_list task_message task_start task_stop task_update usage)
  end

  test "an empty allow list omits the tools capability" do
    runtime = GenAgentServer.MCP.runtime_for_tools(%{"allow" => []})
    refute Map.has_key?(runtime.capabilities, "tools")
    assert Map.has_key?(runtime.capabilities, "resources")

    for version <- ~w(2026-07-28 2025-11-25 2025-06-18) do
      assert {:ok, client} = Snodo.Client.direct(runtime, protocol: version)
      assert {:error, %Snodo.Error{code: -32_601}} = Snodo.Client.list_tools(client)
    end
  end

  test "tool policy rejects invalid fields, values and names" do
    for {policy, error} <- [
          {nil, ~r/mcp.tools must be an object/},
          {%{"alow" => []}, ~r/unknown fields.*alow/},
          {%{"allow" => "run"}, ~r/allow must be a list/},
          {%{"deny" => [42]}, ~r/deny must be a list/},
          {%{"deny" => ["run" | "submit"]}, ~r/deny must be a list/},
          {%{"allow" => ["unknown"]}, ~r/allow has unknown tool names.*unknown/},
          {%{"allow" => [], "deny" => ["unknown"]}, ~r/deny has unknown tool names.*unknown/}
        ] do
      assert_raise ArgumentError, error, fn -> GenAgentServer.MCP.runtime_for_tools(policy) end
    end
  end

  test "job_wait_many returns role-projected snapshots and rejects a hidden member" do
    assert {:ok, _} = GenAgentServer.start_agent("shared", runner_access: true)
    assert {:ok, _} = GenAgentServer.start_agent("private")
    assert {:ok, %{"id" => shared}} = GenAgentServer.ask("shared", "admin result")
    assert {:ok, %{"id" => private}} = GenAgentServer.ask("private", "private result")

    assert {:ok, runner} =
             Snodo.Client.direct(GenAgentServer.MCP.runtime(),
               auth: %{role: :runner, subject: "r"}
             )

    assert {false, %{"jobs" => [job]} = payload} =
             call(runner, "job_wait_many", %{"job_ids" => [shared, shared], "mode" => "all"})

    uri = "gen-agent-server://schemas/job_wait_many/v1"
    assert {:ok, %{"contents" => [%{"text" => schema}]}} = Snodo.Client.read_resource(runner, uri)
    assert :ok = Snodo.Schema.Validator.Basic.validate(payload, JSON.decode!(schema))

    assert %{"id" => ^shared, "status" => "completed"} = job
    refute Map.has_key?(job, "result")
    refute Map.has_key?(job, "prompt")

    assert {true, message} =
             call(runner, "job_wait_many", %{"job_ids" => [shared, private], "mode" => "any"})

    assert message =~ private
    refute message =~ "private result"
  end

  test "HTTP run reports increasing progress for a runner's job before returning its result" do
    Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
    observer = self()

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    {mod, args} =
      GenAgentServer.MCP.http_child_spec(
        port: port,
        token: "fixture-admin",
        runner_token: "fixture-runner"
      )

    start_supervised!({mod, args})

    assert {:ok, runner} =
             Snodo.Client.connect({:http, "http://127.0.0.1:#{port}/mcp"},
               headers: [{"authorization", "Bearer fixture-runner"}]
             )

    on_exit(fn -> Snodo.Client.close(runner) end)

    pending =
      Task.async(fn ->
        Snodo.Client.call_tool(
          runner,
          "run",
          %{"prompt" => "progress-gated", "persona" => "tagger", "wait_seconds" => 8},
          progress: &send(observer, {:progress, &1})
        )
      end)

    assert_receive {:backend_progress_gate, 1, worker}, 2_000
    assert_receive {:progress, %{"progress" => 1} = first}, 2_000
    refute inspect(first) =~ "private stream text"
    send(worker, :continue_progress)

    assert_receive {:backend_progress_gate, 2, ^worker}, 2_000
    assert_receive {:progress, %{"progress" => 2}}, 2_000
    send(worker, :continue_progress)

    assert {:ok, %{"isError" => false, "structuredContent" => %{"job" => job}}} =
             Task.await(pending)

    assert %{"status" => "completed", "result" => %{"text" => "done"}} = job
  end

  test "a blocked progress acknowledgement cannot change the timeout snapshot" do
    Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
    assert {:ok, _} = GenAgentServer.start_agent("progress-timeout")
    assert {:ok, id} = GenAgentServer.submit("progress-timeout", "progress-gated")
    assert_receive {:backend_progress_gate, 1, worker}, 2_000
    observer = self()
    runtime = GenAgentServer.MCP.runtime(instrumentation: {DispatchObserver, observer})
    assert {:ok, client} = Snodo.Client.direct(runtime)

    pending =
      Task.async(fn ->
        Snodo.Client.call_tool(
          client,
          "job_wait",
          %{"job_id" => id, "wait_seconds" => 1, "view" => "summary"},
          progress: fn progress ->
            send(observer, {:progress_pending, progress, self()})

            receive do
              :acknowledge_progress -> :ok
            end
          end
        )
      end)

    assert_receive {:dispatch_started, request}, 2_000
    request_ref = Process.monitor(request)
    send(request, :start_wait)

    assert_receive {:wait_started, ^request, started_at}, 2_000
    assert_receive {:progress_pending, %{"progress" => 1}, consumer}, 2_000
    assert_receive {:wait_finished, ^request, finished_at}, 3_000
    assert finished_at - started_at >= 950
    assert_receive {:DOWN, ^request_ref, :process, ^request, :normal}, 2_000

    send(worker, :continue_progress)
    assert_receive {:backend_progress_gate, 2, ^worker}, 2_000
    send(worker, :continue_progress)

    assert {:ok, %{"status" => "completed", "result" => %{"text" => "done"}}} =
             GenAgentServer.await(id, 3_000)

    send(consumer, :acknowledge_progress)

    assert {:ok, %{"isError" => false, "structuredContent" => %{"job" => job}}} =
             Task.await(pending)

    assert %{"id" => ^id, "status" => "running"} = job
    refute Map.has_key?(job, "result")
  end

  test "progress preserves the single-job error for an empty ID", %{c: client} do
    args = %{"job_id" => "", "wait_seconds" => 1}
    assert {true, text} = call(client, "job_wait", args)

    assert {:ok, %{"isError" => true, "content" => [%{"text" => ^text}]}} =
             Snodo.Client.call_tool(client, "job_wait", args, progress: fn _ -> :ok end)
  end

  test "a runner gets no progress notifications for a visible admin job" do
    assert {:ok, _} = GenAgentServer.start_agent("shared-progress", runner_access: true)
    assert {:ok, id} = GenAgentServer.submit("shared-progress", "session-slow:1250")
    observer = self()

    assert {:ok, runner} =
             Snodo.Client.direct(GenAgentServer.MCP.runtime(),
               auth: %{role: :runner, subject: "r"}
             )

    assert {:ok, %{"isError" => false, "structuredContent" => %{"job" => job}}} =
             Snodo.Client.call_tool(
               runner,
               "job_wait",
               %{"job_id" => id, "wait_seconds" => 3},
               progress: &send(observer, {:progress, &1})
             )

    assert %{"id" => ^id, "status" => "completed"} = job
    refute Map.has_key?(job, "progress")
    refute_received {:progress, _}
  end

  test "options_reference is built from the backend schema", %{c: c} do
    assert {false, %{"options" => opts}} = call(c, "options_reference", %{"backend" => "fake"})
    assert opts["mode"] =~ "normal | loud"
    assert opts["mode"] =~ "text casing"
    assert opts["env"] =~ "sensitive"
    # secret options are marked, so runners can see why an override is refused
    assert opts["token_note"] =~ "[secret"
    assert opts["watchdog_ms"] =~ "admin only"
    # A registration's explicit reserved keys are rejected, so they are not offered.
    refute Map.has_key?(opts, "delay_ms")
    refute Map.has_key?(opts, "legacy_flag")

    assert {false, %{"options" => claude}} =
             call(c, "options_reference", %{"backend" => "claude"})

    assert claude["permission_mode"] =~ "accept_edits"
    assert claude["effort"] =~ "xhigh"
    # Unions keep every member, with enum values in place of the atom.
    assert claude["binary"] =~ "string | bundled"
    assert claude["hermetic"] =~ "boolean"
    assert claude["hermetic"] =~ "project"
    # internal options are not offered
    for key <- ~w(resume session_id stream_fn continue_session), do: refute(claude[key])

    assert {false, %{"options" => %{"_note" => note} = none}} =
             call(c, "options_reference", %{"backend" => "unknown"})

    assert note =~ "No reference"
    assert map_size(none) == 1
  end

  test "run waits for the subagent and returns its result", %{c: c} do
    assert {false, %{"job" => %{"status" => "completed", "result" => %{"text" => text}}}} =
             call(c, "run", %{"prompt" => "hello", "persona" => "tagger", "wait_seconds" => 5})

    assert text =~ "[T] hello"
  end

  test "usage exposes totals and filters", %{c: c} do
    assert {false, %{"agent" => "a"}} =
             call(c, "agent_start", %{"agent" => "a", "persona" => "tagger"})

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(c, "submit", %{"agent" => "a", "prompt" => "hi", "wait_seconds" => 5})

    assert {false, %{"total" => %{"input_tokens" => 1, "output_tokens" => 2}}} =
             call(c, "usage", %{})

    assert {false, %{"agents" => %{"a" => totals}, "total" => totals}} =
             call(c, "usage", %{"agent" => "a", "persona" => "tagger", "backend" => "fake"})

    assert {false, %{"agents" => %{}, "total" => %{"turns" => 0}}} =
             call(c, "usage", %{"backend" => "other"})
  end

  test "run without waiting, then job_wait", %{c: c} do
    {false, %{"job" => %{"id" => id, "status" => st}}} =
      call(c, "run", %{"prompt" => "slow:200", "wait_seconds" => 0})

    assert st in ["queued", "running"]

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(c, "job_wait", %{"job_id" => id, "wait_seconds" => 5})

    assert {false, %{"jobs" => [%{"id" => ^id}]}} = call(c, "job_list", %{})
  end

  test "reads redact env but show security-relevant options, preserving saved values", %{c: c} do
    claude = %{"working_dir" => File.cwd!(), "model" => "haiku"}

    assert {false, _} =
             call(c, "persona_put", %{
               "persona" => "parent",
               "backend" => "claude",
               "options" => claude
             })

    assert {false, _} =
             call(c, "persona_put", %{
               "persona" => "child",
               "extends" => "parent",
               "options" => claude
             })

    # working_dir is `sensitive` (security-relevant) in the Claude schema, but
    # not a secret: operators must be able to see it.
    redacted = claude
    assert {:ok, %{"options" => ^redacted}} = GenAgentServer.get_persona("child")
    assert %{"child" => %{"options" => ^redacted}} = GenAgentServer.list_personas()

    assert {false, %{"persona" => %{"options" => ^redacted}}} =
             call(c, "persona_get", %{"persona" => "child"})

    env = %{"FAKE_TOKEN" => "private-example"}

    assert {false, _} =
             call(c, "agent_start", %{"agent" => "a", "options" => %{"env" => env}})

    assert {false,
            %{
              "options" => %{"env" => "[redacted]"},
              "effective_options" => %{"env" => "[redacted]"}
            }} =
             call(c, "agent_get", %{"agent" => "a"})

    assert {false, %{"options" => %{"env" => "[redacted]"}}} =
             call(c, "agent_update", %{"agent" => "a", "options" => %{"mode" => "loud"}})

    state = :sys.get_state(GenAgentServer.Manager)
    assert state.agents["a"]["options"]["env"] == env
    assert state.personas["child"]["options"] == claude
  end

  test "redacted options round trip through replacement updates", %{c: c} do
    original = %{
      "env" => %{"EXAMPLE" => "private"},
      "working_dir" => File.cwd!(),
      "model" => "haiku"
    }

    assert {false, _} =
             call(c, "persona_put", %{
               "persona" => "roundtrip",
               "backend" => "claude",
               "options" => original
             })

    assert {false, %{"persona" => persona}} = call(c, "persona_get", %{"persona" => "roundtrip"})
    edited = Map.put(persona["options"], "model", "sonnet")

    assert {false, _} =
             call(c, "persona_put", %{
               "persona" => "roundtrip",
               "backend" => "claude",
               "options" => edited
             })

    assert {false, _} =
             call(c, "agent_start", %{
               "agent" => "roundtrip",
               "backend" => "claude",
               "options" => original
             })

    assert {false, %{"options" => options}} = call(c, "agent_get", %{"agent" => "roundtrip"})

    assert {false, _} =
             call(c, "agent_update", %{
               "agent" => "roundtrip",
               "replace_options" => true,
               "options" => Map.put(options, "model", "sonnet")
             })

    state = :sys.get_state(GenAgentServer.Manager)
    expected = Map.put(original, "model", "sonnet")
    assert state.personas["roundtrip"]["options"] == expected
    assert state.agents["roundtrip"]["options"] == expected

    assert {true, message} =
             call(c, "agent_update", %{
               "agent" => "roundtrip",
               "options" => %{"extra_args" => "[redacted]"}
             })

    assert message =~ ~s(option "extra_args" has no stored value)

    assert {true, message} =
             call(c, "persona_put", %{"persona" => "new", "options" => %{"env" => "[redacted]"}})

    assert message =~ ~s(option "env" has no stored value)
  end

  @tag :tmp_dir
  test "failed persistence gives a success warning and leaves the runner alive", %{
    c: c,
    path: path
  } do
    assert {false, _} = call(c, "agent_start", %{"agent" => "a"})
    manager = Process.whereis(GenAgentServer.Manager)
    jobs = Process.whereis(GenAgentServer.Jobs)

    File.rm!(path)
    File.mkdir!(path)

    assert {false, %{"ok" => true, "warning" => "change applied but not persisted: " <> _}} =
             call(c, "persona_put", %{"persona" => "added", "options" => %{}})

    assert {:ok, "b", [persisted: false, warning: "change applied but not persisted: " <> _]} =
             GenAgentServer.start_agent("b")

    assert is_pid(GenAgent.whereis("b"))

    assert {false, %{"ok" => true, "warning" => "change applied but not persisted: " <> _}} =
             call(c, "agent_stop", %{"agent" => "b"})

    assert {:error, {:unknown_agent, "b"}} = GenAgentServer.get_agent("b")
    assert {false, _} = call(c, "persona_get", %{"persona" => "added"})

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(c, "submit", %{"agent" => "a", "prompt" => "hi", "wait_seconds" => 5})

    assert {false, %{"agents" => [%{"has_session" => true}]}} = call(c, "agent_list", %{})
    assert Process.whereis(GenAgentServer.Manager) == manager
    assert Process.whereis(GenAgentServer.Jobs) == jobs
    assert File.ls!(Path.dirname(path)) == ["state.json"]
  end

  test "persona and agent lifecycle with readable errors", %{c: c} do
    assert {true, msg} = call(c, "persona_put", %{"persona" => "x", "options" => %{"nope" => 1}})
    assert msg =~ "unknown option \"nope\""

    assert {true, msg} =
             call(c, "persona_put", %{"persona" => "x", "backend" => "zzz", "options" => %{}})

    assert msg =~ "unknown backend" and msg =~ "fake"

    assert {false, _} =
             call(c, "persona_put", %{"persona" => "loud", "options" => %{"mode" => "loud"}})

    assert {false, %{"agent" => "a"}} =
             call(c, "agent_start", %{"agent" => "a", "persona" => "loud"})

    assert {false, %{"job" => %{"result" => %{"text" => "[NONE] HI" <> _}}}} =
             call(c, "submit", %{"agent" => "a", "prompt" => "hi", "wait_seconds" => 5})

    assert {false, %{"effective_options" => eff}} =
             call(c, "agent_update", %{"agent" => "a", "options" => %{"mode" => nil}})

    refute Map.has_key?(eff, "mode")

    assert {false, %{"agents" => [%{"name" => "a", "has_session" => true}]}} =
             call(c, "agent_list", %{})

    assert {false, _} = call(c, "agent_stop", %{"agent" => "a"})
    assert {true, msg} = call(c, "submit", %{"agent" => "a", "prompt" => "hi"})
    assert msg =~ "unknown_agent"
  end

  test "persona_put accepts extends and persona_list shows it", %{c: c} do
    assert {false, _} =
             call(c, "persona_put", %{"persona" => "kid", "extends" => "tagger", "options" => %{}})

    assert {false, %{"personas" => [%{"name" => "kid", "extends" => "tagger"}, _]}} =
             call(c, "persona_list", %{})
  end

  # snodo's basic validator does not enforce "maximum"; the server clamps waits to 600s.
  test "out-of-range waits are clamped, not honoured", %{c: c} do
    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(c, "run", %{"prompt" => "slow:100", "wait_seconds" => 999_999})
  end
end
