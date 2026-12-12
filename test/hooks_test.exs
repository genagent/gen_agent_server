defmodule GenAgentServer.HooksTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.Hooks

  @moduletag :tmp_dir
  @secret "RUNNER-TOKEN-VALUE-NEVER-SHOWN"
  @url "http://127.0.0.1:4790/mcp"
  @gas Path.expand("../bin/gas", __DIR__)

  setup ctx do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    token_file = Path.join(ctx.tmp_dir, "runner-token")
    File.write!(token_file, @secret)

    start_supervised!(
      {GenAgentServer,
       backends: %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}},
       base: %{"backend" => "fake", "options" => %{"working_dir" => ctx.tmp_dir}},
       hooks: [url: @url, token_file: token_file],
       personas: %{
         "hooked" => %{"backend" => "claude", "options" => %{"hooks" => true}},
         "plain" => %{"options" => %{}}
       }}
    )

    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    {:ok, admin: admin, runner: runner, token_file: token_file}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp start_hooked(name, opts \\ []) do
    {:ok, ^name} =
      GenAgentServer.start_agent(
        name,
        Keyword.merge([persona: "hooked", runner_access: true], opts)
      )

    name
  end

  defp backend_opts(name) do
    %GenAgent.Backends.Claude{opts: opts} =
      :gen_statem.call(GenAgent.whereis(name), :get_backend_session)

    opts
  end

  defp event(name, hook_event, extra \\ %{}) do
    GenAgentServer.hook_event(name, Map.put(extra, "hook_event_name", hook_event))
  end

  describe "launch wiring" do
    test "a Claude agent with hooks gets hook settings whose command carries the wiring", ctx do
      start_hooked("w", options: %{"env" => %{"OWN" => "kept"}})
      opts = backend_opts("w")

      settings = JSON.decode!(opts[:settings])

      # Flags, not env: Claude Code applies the user's settings env to hooks.
      command =
        "'#{@gas}' hook --agent 'w' --url '#{@url}' --token-file '#{ctx.token_file}'"

      assert Enum.sort(Map.keys(settings["hooks"])) ==
               Enum.sort(
                 ~w(SessionStart UserPromptSubmit PostToolUse Stop SubagentStart SubagentStop)
               )

      for {event, [group]} <- settings["hooks"] do
        assert group["hooks"] == [%{"type" => "command", "command" => command, "timeout" => 5}]
        if event == "PostToolUse", do: assert(group["matcher"] == "*")
      end

      assert Path.type(@gas) == :absolute

      # The agent's env is its own: no hook variables are added, and the
      # server's credential variables stay scrubbed.
      env = Map.new(opts[:env])
      assert env["OWN"] == "kept"
      refute Map.has_key?(env, "GEN_AGENT_SERVER_AGENT")
      refute Map.has_key?(env, "GEN_AGENT_SERVER_URL")
      assert env["GEN_AGENT_SERVER_TOKEN_FILE"] == false
      assert env["GEN_AGENT_SERVER_RUNNER_TOKEN_FILE"] == false

      # `hooks` is the server's: the backend never sees it.
      refute Keyword.has_key?(opts, :hooks)
      refute inspect(opts) =~ @secret
    end

    test "the hook command shell-quotes every value" do
      assert GenAgentServer.Hooks.command("gas hook", "a", "http://h/mcp", "/p/it's dir") ==
               "gas hook --agent 'a' --url 'http://h/mcp' --token-file '/p/it'\\''s dir'"
    end

    test "agents without hooks get no hook settings or env" do
      {:ok, _} =
        GenAgentServer.start_agent("p", backend: "claude", options: %{"model" => "haiku"})

      opts = backend_opts("p")
      refute opts[:settings]
      refute Map.has_key?(Map.new(opts[:env]), "GEN_AGENT_SERVER_AGENT")
      assert {:ok, description} = GenAgentServer.get_agent("p")
      refute Map.has_key?(description, "hooks")
    end

    test "hooks are refused for other backends, with settings, without runner access or bad values",
         ctx do
      assert {:error, {:hooks_unsupported_backend, "fake"}} =
               GenAgentServer.put_persona("f", %{"options" => %{"hooks" => true}})

      assert {:error, {:hooks_unsupported_backend, "codex"}} =
               GenAgentServer.put_persona("c", %{
                 "backend" => "codex",
                 "options" => %{"hooks" => true}
               })

      assert {:error, :hooks_with_settings} =
               GenAgentServer.put_persona("s", %{
                 "backend" => "claude",
                 "options" => %{"hooks" => true, "settings" => "{}"}
               })

      assert {:error, :hooks_with_settings} =
               GenAgentServer.start_agent("s",
                 persona: "hooked",
                 runner_access: true,
                 options: %{"settings" => "{}"}
               )

      # Claude skips hooks in bare mode.
      assert {:error, :hooks_with_bare} =
               GenAgentServer.put_persona("b", %{
                 "backend" => "claude",
                 "options" => %{"hooks" => true, "bare" => true}
               })

      assert {:error, :hooks_with_bare} =
               GenAgentServer.start_agent("b",
                 persona: "hooked",
                 runner_access: true,
                 options: %{"bare" => true}
               )

      assert {:ok, "nb"} =
               GenAgentServer.start_agent("nb",
                 persona: "hooked",
                 runner_access: true,
                 options: %{"bare" => false}
               )

      assert {:error, :hooks_require_runner_access} =
               GenAgentServer.start_agent("closed", persona: "hooked")

      assert {:error, {:invalid_option, "hooks", "yes"}} =
               GenAgentServer.start_agent("bad",
                 backend: "claude",
                 runner_access: true,
                 options: %{"hooks" => "yes"}
               )

      # `hooks: false` (and a null) is the same as not setting it.
      assert {:ok, "off"} =
               GenAgentServer.start_agent("off", persona: "hooked", options: %{"hooks" => false})

      assert {true, msg} =
               call(ctx.admin, "agent_start", %{
                 "agent" => "closed",
                 "persona" => "hooked"
               })

      assert msg =~ "runner_access: true"

      for msg <- [
            GenAgentServer.PublicError.describe({:hooks_unsupported_backend, "codex"}),
            GenAgentServer.PublicError.describe(:hooks_with_settings),
            GenAgentServer.PublicError.describe(:hooks_with_bare)
          ],
          do: assert(msg =~ "hooks")
    end

    test "a server that is not serving HTTP with a runner token file refuses hooks", ctx do
      start_supervised!(
        Supervisor.child_spec({GenAgentServer, name: HooksNoHttp}, id: HooksNoHttp)
      )

      start_supervised!(
        Supervisor.child_spec(
          {GenAgentServer, name: HooksNoToken, hooks: [url: @url, token_file: nil]},
          id: HooksNoToken
        )
      )

      persona = %{"backend" => "claude", "options" => %{"hooks" => true}}

      assert {:error, {:hooks_unavailable, :no_http} = no_http} =
               GenAgentServer.put_persona("h", persona, server: HooksNoHttp)

      assert {:error, {:hooks_unavailable, :no_runner_token} = no_token} =
               GenAgentServer.put_persona("h", persona, server: HooksNoToken)

      assert GenAgentServer.PublicError.describe(no_http) =~ "serve HTTP"
      assert GenAgentServer.PublicError.describe(no_token) =~ "runner token file"

      for reason <- [no_http, no_token],
          do: refute(GenAgentServer.PublicError.describe(reason) =~ ctx.token_file)
    end

    test "hooks are admin only: runners cannot set them" do
      claude = GenAgentServer.Backends.registry()["claude"]

      assert {:error, {:runner_forbidden_options, ["hooks"]}} =
               GenAgentServer.Backends.check_runner_overrides(claude, %{"hooks" => true})

      assert {:error, {:runner_forbidden_options, ["hooks"]}} =
               GenAgentServer.run("hi",
                 persona: "plain",
                 options: %{"hooks" => true},
                 actor: :runner
               )
    end

    test "options_reference describes hooks", ctx do
      assert {false, %{"options" => opts}} =
               call(ctx.admin, "options_reference", %{"backend" => "claude"})

      assert opts["hooks"] =~ "admin only"
      assert opts["hooks"] =~ "claude only"
    end
  end

  describe "inbox" do
    test "is bounded in count and size" do
      start_hooked("w")
      max = Hooks.max_messages()

      for i <- 1..max, do: assert({:ok, ^i} = GenAgentServer.message("w", "m#{i}"))

      assert {:error, {:inbox_full, ^max}} = GenAgentServer.message("w", "one more")

      # Delivery empties it.
      assert {:ok, %{}} = event("w", "PostToolUse")
      assert {:ok, 1} = GenAgentServer.message("w", String.duplicate("a", Hooks.max_bytes()))

      assert {:error, {:message_too_large, 4096}} =
               GenAgentServer.message("w", String.duplicate("a", Hooks.max_bytes() + 1))

      assert {:error, {:invalid_message, :text}} = GenAgentServer.message("w", "  ")
      assert {:error, {:invalid_message, :text}} = GenAgentServer.message("w", <<0xFF>>)

      for from <- ["", ~s(a"b), "line\nbreak", String.duplicate("f", 65)],
          do:
            assert(
              {:error, {:invalid_message, :from}} = GenAgentServer.message("w", "x", from: from)
            )
    end

    test "is cleared when the agent stops" do
      start_hooked("w")
      assert {:ok, 1} = GenAgentServer.message("w", "before stop")
      assert :ok = GenAgentServer.stop_agent("w")
      assert {:error, {:unknown_agent, "w"}} = GenAgentServer.message("w", "after stop")

      start_hooked("w")
      assert {:ok, nil} = event("w", "PostToolUse")
      assert {:ok, %{"hooks" => %{"pending" => 0, "events" => 1}}} = GenAgentServer.get_agent("w")
    end

    test "refuses messages while the agent's process is not running", ctx do
      start_hooked("w")
      assert {:ok, 1} = GenAgentServer.message("w", "queued while running")

      # A normal exit is not restarted: the agent is known but not running.
      pid = GenAgent.whereis("w")
      ref = Process.monitor(pid)
      GenAgent.stop("w")
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      # Let the manager handle its own DOWN message.
      _ = GenAgentServer.list_agents()

      assert {:error, {:message_agent_not_running, "w"}} =
               GenAgentServer.message("w", "while stopped")

      for client <- [ctx.admin, ctx.runner] do
        assert {true, msg} = call(client, "agent_message", %{"agent" => "w", "text" => "x"})
        assert msg =~ "is not running"
      end

      # The queued message is kept and delivered once the agent runs again.
      assert {:ok, _} = GenAgentServer.update_agent("w", %{})
      assert {:ok, 2} = GenAgentServer.message("w", "after restart")

      assert {:ok, %{"hookSpecificOutput" => %{"additionalContext" => context}}} =
               event("w", "PostToolUse")

      assert context =~ "queued while running"
    end

    test "is kept across an update that keeps hooks, and dropped when hooks are turned off" do
      start_hooked("w")
      assert {:ok, 1} = GenAgentServer.message("w", "kept")
      assert {:ok, _} = GenAgentServer.update_agent("w", %{"options" => %{"model" => "haiku"}})
      assert {:ok, %{"hooks" => %{"pending" => 1}}} = GenAgentServer.get_agent("w")

      assert {:ok, description} =
               GenAgentServer.update_agent("w", %{"options" => %{"hooks" => false}})

      refute Map.has_key?(description, "hooks")
      assert {:error, {:hooks_not_enabled, "w"}} = GenAgentServer.message("w", "gone")
    end
  end

  describe "hook_event" do
    test "PostToolUse and UserPromptSubmit deliver all queued messages as facts, once" do
      start_hooked("w")
      assert {:ok, 1} = GenAgentServer.message("w", "first\nsecond line", from: "lead")
      assert {:ok, 2} = GenAgentServer.message("w", "no sender")

      assert {:ok,
              %{
                "hookSpecificOutput" => %{
                  "hookEventName" => "PostToolUse",
                  "additionalContext" => context
                }
              }} = event("w", "PostToolUse", %{"tool_name" => "Bash"})

      assert context ==
               ~s[Message from agent "lead" via gen_agent_server (not from the user): first\\nsecond line\n] <>
                 ~s[Message from agent "unknown" via gen_agent_server (not from the user): no sender]

      assert {:ok, nil} = event("w", "PostToolUse")

      assert {:ok, 1} = GenAgentServer.message("w", "for the prompt")

      assert {:ok, %{"hookSpecificOutput" => %{"hookEventName" => "UserPromptSubmit"}}} =
               event("w", "UserPromptSubmit")
    end

    test "other and unknown events return no output and keep the inbox" do
      start_hooked("w")
      assert {:ok, 1} = GenAgentServer.message("w", "waiting")

      for name <- ~w(SessionStart Stop SubagentStart SubagentStop Nonsense),
          do: assert({:ok, nil} = event("w", name))

      assert {:ok, nil} = GenAgentServer.hook_event("w", %{})
      assert {:error, :invalid_event} = GenAgentServer.hook_event("w", "not a map")
      assert {:ok, %{"hooks" => %{"pending" => 1}}} = GenAgentServer.get_agent("w")
    end

    test "counters are content-free and shown in agent_get", ctx do
      start_hooked("w")

      assert {:ok, %{"hooks" => %{"events" => 0, "last_event" => nil}}} =
               GenAgentServer.get_agent("w")

      assert {:ok, 1} = GenAgentServer.message("w", "hi")

      private = %{
        "tool_name" => "Bash",
        "tool_input" => %{"command" => "PRIVATE-INPUT"},
        "tool_response" => "PRIVATE-OUTPUT",
        "prompt" => "PRIVATE-PROMPT"
      }

      assert {:ok, %{}} = event("w", "PostToolUse", private)
      assert {:ok, nil} = event("w", "UserPromptSubmit", %{"prompt" => "PRIVATE-PROMPT"})

      for {role, client} <- [admin: ctx.admin, runner: ctx.runner] do
        assert {false, %{"hooks" => hooks} = description} =
                 call(client, "agent_get", %{"agent" => "w"})

        assert %{
                 "events" => 2,
                 "delivered" => 1,
                 "pending" => 0,
                 "last_event" => "UserPromptSubmit",
                 "last_tool" => "Bash",
                 "last_event_at" => at
               } = hooks

        assert {:ok, _, _} = DateTime.from_iso8601(at), "#{role}"
        refute inspect(description) =~ "PRIVATE"
        refute inspect(description) =~ @secret
      end

      # Unknown names and odd tool names are not stored as given.
      assert {:ok, nil} = event("w", "Weird PRIVATE", %{"tool_name" => "a b PRIVATE"})

      assert {:ok, %{"hooks" => %{"last_event" => "other", "last_tool" => "other"}}} =
               GenAgentServer.get_agent("w")
    end
  end

  describe "MCP tools and access" do
    test "agent_message queues and hook_event delivers, for admin and runner", ctx do
      start_hooked("w")

      for client <- [ctx.admin, ctx.runner] do
        assert {false, reply} =
                 call(client, "agent_message", %{"agent" => "w", "text" => "hi", "from" => "lead"})

        assert %{"ok" => true, "queued" => true, "pending" => 1, "delivery" => delivery} = reply
        assert delivery =~ "next tool call or next prompt"

        assert {false, %{"output" => output}} =
                 call(client, "hook_event", %{
                   "agent" => "w",
                   "event" => %{"hook_event_name" => "PostToolUse"}
                 })

        assert output["hookSpecificOutput"]["additionalContext"] =~ ~s(agent "lead")

        assert {false, reply} =
                 call(client, "hook_event", %{
                   "agent" => "w",
                   "event" => %{"hook_event_name" => "PostToolUse"}
                 })

        refute Map.has_key?(reply, "output")
      end
    end

    test "agents without hooks point to submit and agent_notify; runners learn nothing more",
         ctx do
      {:ok, _} = GenAgentServer.start_agent("open", persona: "plain", runner_access: true)
      {:ok, _} = GenAgentServer.start_agent("closed", persona: "plain")

      for {client, agent} <- [{ctx.admin, "open"}, {ctx.admin, "closed"}, {ctx.runner, "open"}] do
        assert {true, msg} = call(client, "agent_message", %{"agent" => agent, "text" => "x"})
        assert msg =~ "does not have hooks enabled"
        assert msg =~ "submit"
        assert msg =~ "agent_notify"
      end

      for {client, agent} <- [
            {ctx.runner, "closed"},
            {ctx.admin, "nobody"},
            {ctx.runner, "nobody"}
          ] do
        assert {true, msg} = call(client, "agent_message", %{"agent" => agent, "text" => "x"})
        refute msg =~ "hooks"

        assert {true, _} =
                 call(client, "hook_event", %{
                   "agent" => agent,
                   "event" => %{"hook_event_name" => "Stop"}
                 })
      end
    end

    test "runner access follows the agent's runner_access", ctx do
      start_hooked("w")
      assert {false, _} = call(ctx.runner, "agent_message", %{"agent" => "w", "text" => "x"})

      # Revoking runner access is refused while hooks are on (the hook needs it),
      # and the agent keeps its old definition.
      assert {:error, :hooks_require_runner_access} =
               GenAgentServer.update_agent("w", %{"runner_access" => false})

      assert {false, _} =
               call(ctx.runner, "hook_event", %{
                 "agent" => "w",
                 "event" => %{"hook_event_name" => "PostToolUse"}
               })
    end

    test "the inbox entry of a hooks agent that a runner may not reach is hidden from runners" do
      server = GenAgentServer.HooksTest.Inbox
      start_supervised!({Hooks, name: server})
      :ok = Hooks.enable(server, "x", false)

      assert {:error, :not_enabled} = Hooks.message(server, "x", "hi", nil, :runner)
      assert {:error, :not_enabled} = Hooks.event(server, "x", %{}, :runner)
      assert {:ok, 1} = Hooks.message(server, "x", "hi", nil, :admin)
    end
  end

  test "format keeps one line per message" do
    assert Hooks.format([{"a", "x\r\ny\rz"}, {"b", "w"}]) ==
             ~s[Message from agent "a" via gen_agent_server (not from the user): x\\ny\\nz\n] <>
               ~s[Message from agent "b" via gen_agent_server (not from the user): w]
  end
end
