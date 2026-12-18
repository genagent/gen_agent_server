defmodule GenAgentServer.RunnerPolicyTest do
  use ExUnit.Case, async: false
  alias GenAgentServer.MCP.HTTPPost

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {GenAgentServer,
       backends: %{
         "fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]},
         "plain" => %{module: GenAgentServer.FakeSchemalessBackend}
       },
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{
         "tagger" => %{"options" => %{"persona_tag" => "T"}},
         "plain" => %{"backend" => "plain", "options" => %{}}
       }}
    )

    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    {:ok, admin: admin, runner: runner}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
  end

  test "runner clients cannot create, update or delete personas and agents", ctx do
    {:ok, _} = GenAgentServer.start_agent("a", persona: "tagger")

    for {tool, args} <- [
          {"persona_put", %{"persona" => "x", "options" => %{}}},
          {"persona_delete", %{"persona" => "tagger"}},
          {"agent_start", %{"agent" => "b"}},
          {"agent_update", %{"agent" => "a", "options" => %{}}},
          {"agent_stop", %{"agent" => "a"}},
          {"agent_delete", %{"agent" => "a"}}
        ] do
      assert {true, msg} = call(ctx.runner, tool, args)
      assert msg =~ "#{tool} requires the admin token"
    end

    assert Map.has_key?(GenAgentServer.list_personas(), "tagger")
    refute Map.has_key?(GenAgentServer.list_personas(), "x")
    assert {:ok, _} = GenAgentServer.get_agent("a")
    refute match?({:ok, _}, GenAgentServer.get_agent("b"))

    # The admin client is unaffected.
    assert {false, _} = call(ctx.admin, "persona_put", %{"persona" => "x", "options" => %{}})
  end

  test "runner clients can read, run, submit, wait, cancel and notify", ctx do
    {:ok, _} = GenAgentServer.start_agent("a", persona: "tagger", runner_access: true)

    assert {false, %{"personas" => _}} = call(ctx.runner, "persona_list", %{})
    assert {false, %{"agents" => _}} = call(ctx.runner, "agent_list", %{})
    assert {false, _} = call(ctx.runner, "agent_get", %{"agent" => "a"})

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "tagger"})

    assert {false, %{"job" => %{"id" => id}}} =
             call(ctx.runner, "submit", %{"agent" => "a", "prompt" => "slow:50"})

    assert {false, %{"job" => _}} = call(ctx.runner, "job_wait", %{"job_id" => id})
    assert {false, _} = call(ctx.runner, "job_get", %{"job_id" => id})
    assert {false, _} = call(ctx.runner, "job_cancel", %{"job_id" => id})
    assert {false, _} = call(ctx.runner, "agent_notify", %{"agent" => "a", "event" => "ping"})
    assert {false, _} = call(ctx.runner, "usage", %{})
  end

  test "run options: harmless ones pass, sensitive and internal ones are rejected", ctx do
    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "options" => %{"persona_tag" => "mine"}
             })

    for key <- ["env", "legacy_flag"] do
      assert {true, msg} =
               call(ctx.runner, "run", %{
                 "prompt" => "hi",
                 "persona" => "tagger",
                 "options" => %{key => "TOP-SECRET-VALUE"}
               })

      assert msg =~ inspect(key)
      assert msg =~ "runner access"
      refute msg =~ "TOP-SECRET-VALUE"
    end

    # Unsetting a sensitive option is also an override.
    assert {true, msg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "options" => %{"env" => nil}
             })

    assert msg =~ ~s("env")

    # Only keys the schema describes are allowed; unknown ones are named.
    assert {true, msg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "options" => %{"nonsense" => "SECRET-V", "watchdog_ms" => nil}
             })

    assert msg =~ ~s("nonsense")
    assert msg =~ ~s("watchdog_ms")
    refute msg =~ "SECRET-V"

    # Admins may set them.
    assert {false, _} =
             call(ctx.admin, "run", %{
               "prompt" => "hi",
               "options" => %{"env" => %{"A" => "1"}}
             })
  end

  test "runner run needs an existing persona and may not override the backend", ctx do
    assert {true, msg} = call(ctx.runner, "run", %{"prompt" => "hi"})
    assert msg =~ "requires an existing persona"

    assert {true, msg} =
             call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "nope"})

    assert msg =~ "nope"

    assert {true, msg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "backend" => "plain"
             })

    assert msg =~ "cannot override the backend"
    assert GenAgentServer.list_agents() == []
  end

  test "runner reads redact sensitive, internal and secret options and schemaless values", ctx do
    {:ok, _} =
      GenAgentServer.put_persona("rich", %{
        "options" => %{"persona_tag" => "vis", "env" => %{"K" => "v"}, "token_note" => "SECRET-V"}
      })

    {:ok, _} =
      GenAgentServer.put_persona("plainer", %{"backend" => "plain", "options" => %{"mode" => "m"}})

    {:ok, _} = GenAgentServer.start_agent("ag", persona: "rich", runner_access: true)

    assert {false, %{"persona" => %{"options" => opts}}} =
             call(ctx.runner, "persona_get", %{"persona" => "rich"})

    assert opts == %{"persona_tag" => "vis", "env" => "[redacted]", "token_note" => "[redacted]"}

    assert {false, %{"persona" => %{"options" => %{"mode" => "[redacted]"}}}} =
             call(ctx.runner, "persona_get", %{"persona" => "plainer"})

    assert {false, %{"effective_options" => eff}} =
             call(ctx.runner, "agent_get", %{"agent" => "ag"})

    assert eff["persona_tag"] == "vis"
    assert eff["token_note"] == "[redacted]"
  end

  test "admin reads redact env and secret options only; persistence keeps real values", ctx do
    {:ok, _} =
      GenAgentServer.put_persona("rich2", %{
        "options" => %{
          "persona_tag" => "vis",
          "scope" => "read-only",
          "env" => %{"K" => "v"},
          "token_note" => "SECRET-V"
        }
      })

    {:ok, _} = GenAgentServer.start_agent("ag2", persona: "rich2")

    assert {false, %{"persona" => %{"options" => opts}}} =
             call(ctx.admin, "persona_get", %{"persona" => "rich2"})

    # Sensitive but not secret stays visible; env and secret are hidden.
    assert opts == %{
             "persona_tag" => "vis",
             "scope" => "read-only",
             "env" => "[redacted]",
             "token_note" => "[redacted]"
           }

    assert {false, %{"options" => aopts, "effective_options" => eff}} =
             call(ctx.admin, "agent_get", %{"agent" => "ag2"})

    assert aopts == %{} or aopts["token_note"] in [nil, "[redacted]"]
    assert eff["token_note"] == "[redacted]"
    assert eff["scope"] == "read-only"

    assert {false, %{"personas" => personas}} = call(ctx.admin, "persona_list", %{})
    refute inspect(personas) =~ "SECRET-V"
    refute inspect(call(ctx.admin, "agent_list", %{})) =~ "SECRET-V"

    # Reading and writing back what an admin saw keeps the real values.
    assert {:ok, _} = GenAgentServer.put_persona("rich2", %{"options" => opts})
    stored = :sys.get_state(GenAgentServer.Manager).personas["rich2"]["options"]
    assert stored["token_note"] == "SECRET-V"
    assert stored["env"] == %{"K" => "v"}
  end

  test "runners get full details only for jobs a runner created", ctx do
    {:ok, _} = GenAgentServer.start_agent("a", persona: "tagger", runner_access: true)
    {:ok, admin_job} = GenAgentServer.ask("a", "admin prompt")

    assert {false, %{"job" => seen}} = call(ctx.runner, "job_get", %{"job_id" => admin_job["id"]})

    # Labels: the agent had runner_access when the job was submitted.
    assert Map.keys(seen) --
             ~w(id label labels agent status submitted_at started_at finished_at usage cost_usd) ==
             []

    refute Map.has_key?(seen, "prompt")
    refute Map.has_key?(seen, "result")

    assert {false, %{"job" => waited}} =
             call(ctx.runner, "job_wait", %{"job_id" => admin_job["id"], "wait_seconds" => 1})

    refute Map.has_key?(waited, "result")

    assert {false, %{"job" => %{"id" => rid}}} =
             call(ctx.runner, "submit", %{
               "agent" => "a",
               "prompt" => "runner prompt",
               "wait_seconds" => 5
             })

    assert {false, %{"job" => mine}} = call(ctx.runner, "job_get", %{"job_id" => rid})
    assert mine["result"]["text"] =~ "runner prompt"

    assert {false, %{"jobs" => jobs}} = call(ctx.runner, "job_list", %{})
    listed = Enum.find(jobs, &(&1["id"] == admin_job["id"]))
    refute Map.has_key?(listed, "prompt")
    # The metadata projection is returned directly, with its timestamps and usage.
    assert %{"started_at" => _, "finished_at" => _, "usage" => _, "cost_usd" => _} = listed
    assert Enum.find(jobs, &(&1["id"] == rid))["prompt"] =~ "runner prompt"

    # Admin responses are unchanged: the creator is private metadata.
    assert {false, %{"job" => full}} = call(ctx.admin, "job_get", %{"job_id" => admin_job["id"]})
    assert full["result"]["text"] =~ "admin prompt"

    for job <- [full, mine, admin_job],
        do: refute(Map.has_key?(job, "created_by"))

    assert GenAgentServer.job_created_by(rid) == :runner
    assert GenAgentServer.job_created_by(admin_job["id"]) == :admin
  end

  test "backends without a schema accept no option overrides from runners", ctx do
    assert {true, msg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "plain",
               "options" => %{"mode" => "loud"}
             })

    assert msg =~ "no option schema"
    assert msg =~ ~s("mode")
    refute msg =~ "loud"

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "plain"})
  end

  describe "HTTP tokens" do
    setup do
      port = GenAgentServer.TestLoopback.port()

      {mod, args} =
        GenAgentServer.MCP.http_child_spec(
          port: port,
          token: "admin-tok",
          runner_token: "run-tok"
        )

      start_supervised!({mod, args})
      {:ok, url: "http://127.0.0.1:#{port}/mcp"}
    end

    defp rpc(url, token, body, extra \\ []) do
      headers =
        [{"accept", "application/json, text/event-stream"}, {"authorization", "Bearer " <> token}] ++
          extra

      HTTPPost.post(url, headers, JSON.encode!(body), 10_000)
    end

    defp session(url, token) do
      {:ok, 200, h, _} =
        rpc(url, token, %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{
            "protocolVersion" => "2025-06-18",
            "capabilities" => %{},
            "clientInfo" => %{"name" => "t", "version" => "0"}
          }
        })

      sid = Enum.find_value(h, fn {k, v} -> k == "mcp-session-id" && v end)

      extra =
        [{"mcp-protocol-version", "2025-06-18"}] ++
          if(sid, do: [{"mcp-session-id", sid}], else: [])

      rpc(url, token, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}, extra)
      extra
    end

    defp tool(url, token, extra, name, args) do
      {:ok, 200, _, body} =
        rpc(
          url,
          token,
          %{
            "jsonrpc" => "2.0",
            "id" => 2,
            "method" => "tools/call",
            "params" => %{"name" => name, "arguments" => args}
          },
          extra
        )

      body =
        body
        |> String.split("\n")
        |> Enum.find_value(body, &(&1 =~ "data:" && String.trim_leading(&1, "data:")))

      JSON.decode!(body)["result"]
    end

    test "the runner token is restricted, the admin token is not, others are refused", %{url: url} do
      assert {:ok, 401, _, _} =
               rpc(url, "wrong", %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})

      extra = session(url, "run-tok")
      put = %{"persona" => "viaruntoken", "options" => %{}}
      assert %{"isError" => true} = tool(url, "run-tok", extra, "persona_put", put)
      refute Map.has_key?(GenAgentServer.list_personas(), "viaruntoken")
      assert %{"isError" => false} = tool(url, "run-tok", extra, "persona_list", %{})

      extra = session(url, "admin-tok")
      assert %{"isError" => false} = tool(url, "admin-tok", extra, "persona_put", put)
      assert Map.has_key?(GenAgentServer.list_personas(), "viaruntoken")
    end
  end

  defmodule WatchdogSchemaBackend do
    @moduledoc false
    def options_schema,
      do: [watchdog_ms: %{type: :integer}, env: %{type: :map}, mode: %{type: :string}]
  end

  test "env and watchdog_ms are never runner-settable, even when a backend describes them unflagged" do
    spec = %{module: WatchdogSchemaBackend}
    assert :ok = GenAgentServer.Backends.check_runner_overrides(spec, %{"mode" => "x"})

    assert {:error, {:runner_forbidden_options, ["env", "watchdog_ms"]}} =
             GenAgentServer.Backends.check_runner_overrides(spec, %{
               "watchdog_ms" => 1,
               "env" => %{},
               "mode" => "x"
             })
  end
end
