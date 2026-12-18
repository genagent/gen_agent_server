defmodule GenAgentServer.ScopedAccessTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.MCP.RequestGate
  alias GenAgentServer.Scope

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    :ok
  end

  defp boot(extra \\ []) do
    opts =
      Keyword.merge(
        [backends: @backends, base: @base, personas: %{"p" => %{}, "q" => %{}}],
        extra
      )

    start_supervised!({GenAgentServer, opts}, restart: :temporary)
  end

  defp scope!(name, config) do
    {:ok, scope} = Scope.new(name, config)
    scope
  end

  defp client(nil), do: client(%{})

  defp client(%Scope{} = scope),
    do: client(%{role: :runner, subject: "principal:" <> scope.name, scope: scope})

  defp client(:runner), do: client(%{role: :runner, subject: "r"})

  defp client(auth) do
    {:ok, c} =
      if auth == %{},
        do: Snodo.Client.direct(GenAgentServer.MCP.runtime()),
        else: Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: auth)

    c
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp names(%{"agents" => agents}), do: Enum.map(agents, & &1["name"])

  defp wait_until(fun, tries \\ 150) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        wait_until(fun, tries - 1)
    end
  end

  defp running?(id), do: match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(id))

  describe "Scope.new/2" do
    test "builds a scope and refuses bad or unknown keys" do
      assert {:ok, %Scope{name: "a", session_agent: "lead"} = s} =
               Scope.new("a", %{
                 "agents" => ["x"],
                 "agent_labels" => %{"owner" => "a"},
                 "personas" => ["p"],
                 "session_agent" => "lead"
               })

      assert MapSet.member?(s.agents, "x")
      assert {:ok, %Scope{}} = Scope.new("b", %{})
      assert {:error, _} = Scope.new("Bad Name", %{})
      assert {:error, "unknown key(s) agent"} = Scope.new("a", %{"agent" => ["x"]})
      assert {:error, _} = Scope.new("a", %{"agents" => "x"})
      assert {:error, _} = Scope.new("a", %{"personas" => [1]})
      assert {:error, _} = Scope.new("a", %{"agent_labels" => %{"bad key" => "v"}})
      assert {:error, _} = Scope.new("a", %{"session_agent" => 1})
      # Agent names follow the agent name rules, so a typo is refused.
      assert {:error, _} = Scope.new("a", %{"session_agent" => "Lead"})
      assert {:error, _} = Scope.new("a", %{"agents" => ["Named"]})
      assert {:error, _} = Scope.new("a", "nope")
    end
  end

  describe "the request gate" do
    test "a principal token authenticates as a runner with its scope" do
      scope = scope!("a", %{})

      state =
        RequestGate.init(
          [port: 4790, token: "admin", runner_token: "runner", principals: [{"ptok", scope}]],
          %{path: "/mcp"}
        )

      req = fn token ->
        %{headers: [{"host", "127.0.0.1:4790"}, {"authorization", "Bearer " <> token}]}
      end

      assert {:ok, %{role: :admin}} = RequestGate.check(req.("admin"), state)
      assert {:ok, %{role: :runner} = runner} = RequestGate.check(req.("runner"), state)
      refute Map.has_key?(runner, :scope)

      assert {:ok, %{role: :runner, scope: ^scope, subject: "principal:a"}} =
               RequestGate.check(req.("ptok"), state)

      assert {:response, %{status: 401}} = RequestGate.check(req.("nope"), state)
    end

    test "principal configuration is validated" do
      a = scope!("a", %{})
      gate = fn opts -> RequestGate.init([port: 4790] ++ opts, %{path: "/mcp"}) end

      assert_raise ArgumentError, ~r/require token/, fn -> gate.(principals: [{"t", a}]) end

      assert_raise ArgumentError, ~r/must differ/, fn ->
        gate.(token: "t", principals: [{"t", a}])
      end

      assert_raise ArgumentError, ~r/must differ/, fn ->
        gate.(token: "x", runner_token: "r", principals: [{"r", a}])
      end

      assert_raise ArgumentError, ~r/must differ/, fn ->
        gate.(token: "x", principals: [{"t", a}, {"t", scope!("b", %{})}])
      end

      assert_raise ArgumentError, ~r/unique/, fn ->
        gate.(token: "x", principals: [{"t1", a}, {"t2", a}])
      end

      assert_raise ArgumentError, ~r/pairs/, fn -> gate.(token: "x", principals: [{"t", %{}}]) end
    end
  end

  describe "agents" do
    setup do
      boot()

      {:ok, _} =
        GenAgentServer.start_agent("a-own", runner_access: true, labels: %{"owner" => "a"})

      {:ok, _} =
        GenAgentServer.start_agent("b-own", runner_access: true, labels: %{"owner" => "b"})

      {:ok, _} = GenAgentServer.start_agent("named", runner_access: true)
      {:ok, _} = GenAgentServer.start_agent("closed", labels: %{"owner" => "a"})
      {:ok, _} = GenAgentServer.start_agent("open", runner_access: true)

      a =
        scope!("a", %{
          "agents" => ["named", "closed"],
          "agent_labels" => %{"owner" => "a"},
          "personas" => ["p"]
        })

      b = scope!("b", %{"agent_labels" => %{"owner" => "b"}})
      {:ok, a: a, b: b, ca: client(a), cb: client(b), runner: client(:runner), admin: client(nil)}
    end

    test "each principal lists and reads only its scope; runner and admin are unchanged", ctx do
      assert {false, list} = call(ctx.ca, "agent_list", %{})
      assert names(list) == ["a-own", "named"]
      assert {false, list} = call(ctx.cb, "agent_list", %{})
      assert names(list) == ["b-own"]
      assert {false, list} = call(ctx.runner, "agent_list", %{})
      assert names(list) == ["a-own", "b-own", "named", "open"]
      assert {false, list} = call(ctx.admin, "agent_list", %{})
      assert names(list) == ["a-own", "b-own", "closed", "named", "open"]

      # A label filter narrows within the scope only.
      assert {false, list} = call(ctx.cb, "agent_list", %{"labels" => %{"owner" => "a"}})
      assert names(list) == []

      assert {false, %{"name" => "a-own"}} = call(ctx.ca, "agent_get", %{"agent" => "a-own"})

      for agent <- ["b-own", "open", "closed", "missing"] do
        assert {true, text} = call(ctx.ca, "agent_get", %{"agent" => agent})
        assert text =~ "unknown_agent"
      end

      # Redaction is the runner's.
      assert {false, desc} = call(ctx.ca, "agent_get", %{"agent" => "a-own"})
      refute Map.has_key?(desc, "reason")
    end

    test "submit, notify and cancel reach only the scope", ctx do
      assert {true, _} = call(ctx.ca, "submit", %{"agent" => "b-own", "prompt" => "hi"})
      assert {true, _} = call(ctx.ca, "submit", %{"agent" => "closed", "prompt" => "hi"})
      assert {true, _} = call(ctx.ca, "agent_notify", %{"agent" => "b-own", "event" => "x"})
      assert {false, _} = call(ctx.ca, "agent_notify", %{"agent" => "a-own", "event" => "x"})

      assert {false, %{"job" => %{"id" => job, "prompt" => "slow:2000"}}} =
               call(ctx.ca, "submit", %{"agent" => "a-own", "prompt" => "slow:2000"})

      # B cannot see or cancel it; A can.
      assert {true, _} = call(ctx.cb, "job_get", %{"job_id" => job})
      assert {true, _} = call(ctx.cb, "job_cancel", %{"job_id" => job})

      assert {false, %{"job" => %{"status" => s}}} =
               call(ctx.ca, "job_cancel", %{"job_id" => job})

      assert s in ["cancelled", "interrupted"]
    end

    test "run uses only the scope's personas and its agent is the principal's own", ctx do
      assert {true, text} = call(ctx.ca, "run", %{"prompt" => "hi", "persona" => "q"})
      assert text =~ "unknown_persona"

      # No personas listed: no run at all.
      assert {true, _} = call(ctx.cb, "run", %{"prompt" => "hi", "persona" => "p"})

      assert {false, %{"job" => %{"id" => id, "agent" => agent}}} =
               call(ctx.ca, "run", %{
                 "prompt" => "slow:1500",
                 "persona" => "p",
                 "wait_seconds" => 0
               })

      wait_until(fn -> running?(id) end)

      assert {false, list} = call(ctx.ca, "agent_list", %{})
      assert agent in names(list)
      assert {false, list} = call(ctx.cb, "agent_list", %{})
      refute agent in names(list)
      assert {true, _} = call(ctx.cb, "job_get", %{"job_id" => id})

      # Persona reads show only the scope's personas.
      assert {false, %{"personas" => personas}} = call(ctx.ca, "persona_list", %{})
      assert Enum.map(personas, & &1["name"]) == ["p"]
      assert {true, _} = call(ctx.ca, "persona_get", %{"persona" => "q"})
      assert {false, _} = call(ctx.ca, "persona_get", %{"persona" => "p"})
    end

    test "jobs: full details only for its own, metadata for others in scope, nothing outside",
         ctx do
      {:ok, admin_job} = GenAgentServer.submit("a-own", "hi")
      {:ok, other_job} = GenAgentServer.submit("b-own", "hi")
      {:ok, _} = GenAgentServer.await(admin_job, 5_000)
      {:ok, _} = GenAgentServer.await(other_job, 5_000)

      assert {false, %{"job" => %{"id" => own}}} =
               call(ctx.ca, "submit", %{
                 "agent" => "a-own",
                 "prompt" => "mine",
                 "wait_seconds" => 5
               })

      assert {false, %{"job" => full}} = call(ctx.ca, "job_get", %{"job_id" => own})
      assert full["prompt"] == "mine"
      assert {false, %{"job" => meta}} = call(ctx.ca, "job_get", %{"job_id" => admin_job})
      refute Map.has_key?(meta, "prompt")
      assert {true, _} = call(ctx.ca, "job_get", %{"job_id" => other_job})

      assert {false, %{"jobs" => jobs}} = call(ctx.ca, "job_list", %{})
      ids = Enum.map(jobs, & &1["id"])
      assert own in ids and admin_job in ids
      refute other_job in ids

      assert {false, %{"jobs" => summaries}} =
               call(ctx.ca, "job_list", %{"view" => "summary", "limit" => 50})

      refute other_job in Enum.map(summaries, & &1["id"])
      admin_summary = Enum.find(summaries, &(&1["id"] == admin_job))
      refute Map.has_key?(admin_summary, "progress")

      # The plain runner token sees a principal's job as metadata only.
      assert {false, %{"job" => runner_view}} = call(ctx.runner, "job_get", %{"job_id" => own})
      refute Map.has_key?(runner_view, "prompt")
      refute Map.has_key?(runner_view, "result")
    end

    test "Elixir API job reads honour the scope", ctx do
      {:ok, other_job} = GenAgentServer.submit("b-own", "hi")
      {:ok, _} = GenAgentServer.await(other_job, 5_000)

      assert {:error, {:unknown_job, ^other_job}} =
               GenAgentServer.get_job(other_job, scope: ctx.a)

      assert {:error, {:unknown_job, _}} =
               GenAgentServer.get_job(other_job, scope: ctx.a, view: :summary)

      assert {:error, {:unknown_job, _}} = GenAgentServer.await(other_job, 1_000, scope: ctx.a)
      assert {:ok, %{"id" => ^other_job}} = GenAgentServer.get_job(other_job, scope: ctx.b)
      assert {:ok, %{"id" => ^other_job}} = GenAgentServer.await(other_job, 1_000, scope: ctx.b)
    end

    test "cancel follows read access when an agent name is reused", ctx do
      {:ok, _} = GenAgentServer.start_agent("x", runner_access: true, labels: %{"owner" => "b"})
      {:ok, job} = GenAgentServer.submit("x", "hi", scope: ctx.b)
      {:ok, _} = GenAgentServer.await(job, 5_000)
      assert {false, _} = call(ctx.cb, "job_get", %{"job_id" => job})

      :ok = GenAgentServer.delete_agent("x")
      {:ok, _} = GenAgentServer.start_agent("x", runner_access: true, labels: %{"owner" => "a"})

      # A reaches the new "x" but not the job of the old one: reads and cancel
      # both say unknown.
      assert {true, read} = call(ctx.ca, "job_get", %{"job_id" => job})
      assert {true, cancel} = call(ctx.ca, "job_cancel", %{"job_id" => job})
      assert read =~ "unknown_job" and cancel =~ "unknown_job"
      refute cancel =~ "completed"

      # B no longer reaches "x" but may still cancel (a no-op) its own job.
      assert {false, %{"job" => %{"status" => "completed"}}} =
               call(ctx.cb, "job_cancel", %{"job_id" => job})
    end

    test "tools that are not scope-aware are refused", ctx do
      for {tool, args} <- [
            {"monitor", %{}},
            {"usage", %{}},
            {"task_list", %{}},
            {"task_get", %{"task_id" => "t"}},
            {"agent_message", %{"agent" => "a-own", "text" => "hi"}}
          ] do
        assert {true, text} = call(ctx.ca, tool, args)
        assert text =~ "scope_unsupported", tool
      end

      # The runner keeps them.
      assert {false, _} = call(ctx.runner, "monitor", %{})
    end
  end

  test "a queued job fails when a label change takes the agent out of scope" do
    boot(max_concurrent: 1)
    {:ok, _} = GenAgentServer.start_agent("blocker")
    {:ok, _} = GenAgentServer.start_agent("a-own", runner_access: true, labels: %{"owner" => "a"})
    a = scope!("a", %{"agent_labels" => %{"owner" => "a"}})
    ca = client(a)

    {:ok, blocker} = GenAgentServer.submit("blocker", "slow:500")
    wait_until(fn -> running?(blocker) end)

    assert {false, %{"job" => %{"id" => queued, "status" => "queued"}}} =
             call(ca, "submit", %{"agent" => "a-own", "prompt" => "hi"})

    {:ok, _} = GenAgentServer.update_agent("a-own", %{"labels" => %{"owner" => "z"}})
    assert {:ok, %{"status" => "failed"}} = GenAgentServer.await(queued, 5_000)
    assert GenAgentServer.job_error_code(queued) == "not_permitted"
    assert {false, %{"agents" => []}} = call(ca, "agent_list", %{})
  end

  @tag :tmp_dir
  test "a principal keeps full details of its jobs across a restart", %{tmp_dir: dir} do
    store = {GenAgentServer.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    boot(job_store: store)
    {:ok, _} = GenAgentServer.start_agent("a-own", runner_access: true, labels: %{"owner" => "a"})
    a = scope!("a", %{"agent_labels" => %{"owner" => "a"}})

    assert {false, %{"job" => %{"id" => id}}} =
             call(client(a), "submit", %{
               "agent" => "a-own",
               "prompt" => "mine",
               "wait_seconds" => 5
             })

    stop_supervised!(GenAgentServer)
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    boot(job_store: store)

    assert {false, %{"job" => %{"prompt" => "mine"}}} =
             call(client(a), "job_get", %{"job_id" => id})

    assert {true, _} = call(client(scope!("b", %{})), "job_get", %{"job_id" => id})
  end

  describe "session agent" do
    test "calls made while the session agent runs a job are that job's children" do
      boot(max_delegation_children: 1)
      {:ok, _} = GenAgentServer.start_agent("lead")
      {:ok, _} = GenAgentServer.start_agent("w1", runner_access: true, labels: %{"owner" => "o"})
      {:ok, _} = GenAgentServer.start_agent("w2", runner_access: true, labels: %{"owner" => "o"})

      o =
        scope!("o", %{
          "agent_labels" => %{"owner" => "o"},
          "personas" => ["p"],
          "session_agent" => "lead"
        })

      co = client(o)

      # Idle session agent: top-level.
      assert {false, %{"job" => %{"parent_job" => nil, "depth" => 0}}} =
               call(co, "submit", %{"agent" => "w1", "prompt" => "hi", "wait_seconds" => 5})

      {:ok, turn} = GenAgentServer.submit("lead", "slow:2000")
      wait_until(fn -> running?(turn) end)

      # Busy: the server sets parent_job, stated or not.
      assert {false, %{"job" => %{"parent_job" => ^turn, "root_job" => ^turn, "depth" => 1}}} =
               call(co, "submit", %{"agent" => "w1", "prompt" => "hi"})

      # Leaving parent_job out does not skip the fan-out limit.
      assert {true, text} = call(co, "submit", %{"agent" => "w2", "prompt" => "hi"})
      assert text =~ "delegation_limit"

      assert {true, text} =
               call(co, "run", %{"prompt" => "hi", "persona" => "p"})

      assert text =~ "delegation_limit"

      # The refused run left no agent behind.
      assert {false, list} = call(co, "agent_list", %{})
      assert names(list) == ["w1", "w2"]

      # Stating another parent is refused.
      {:ok, other} = GenAgentServer.submit("w2", "slow:2000")

      assert {true, text} =
               call(co, "submit", %{"agent" => "w1", "prompt" => "hi", "parent_job" => other})

      assert text =~ "session agent"
    end
  end
end
