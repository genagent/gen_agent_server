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
    {:ok, _} = GenAgentServer.start_agent("a", persona: "tagger")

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
               "options" => %{"env" => nil}
             })

    assert msg =~ ~s("env")

    # Admins may set them (here the backend rejects the internal one itself).
    assert {false, _} =
             call(ctx.admin, "run", %{
               "prompt" => "hi",
               "options" => %{"env" => %{"A" => "1"}}
             })
  end

  test "backends without a schema accept no option overrides from runners", ctx do
    assert {true, msg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "plain",
               "options" => %{"mode" => "loud"}
             })

    assert msg =~ "without an option schema"
    refute msg =~ "loud"

    assert {false, %{"job" => %{"status" => "completed"}}} =
             call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "plain"})
  end

  describe "HTTP tokens" do
    setup do
      port = 40_000 + :rand.uniform(9_000)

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
end
