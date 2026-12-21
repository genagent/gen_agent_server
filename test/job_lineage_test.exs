defmodule GenAgentServer.JobLineageTest do
  use ExUnit.Case, async: false

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    :ok
  end

  defp boot(extra \\ []) do
    opts = Keyword.merge([backends: @backends, base: @base, personas: %{"p" => %{}}], extra)
    start_supervised!({GenAgentServer, opts}, restart: :temporary)
  end

  # Submits a slow prompt and waits until it is running.
  defp running_job(agent, ms \\ 2_000) do
    {:ok, id} = GenAgentServer.submit(agent, "slow:#{ms}")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(id)) end)
    id
  end

  defp wait_until(fun, tries \\ 100) do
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

  defp lineage(id) do
    {:ok, job} = GenAgentServer.get_job(id)
    Map.take(job, ["parent_job", "root_job", "depth"])
  end

  test "top-level jobs have no lineage; delegated jobs record parent, root and depth" do
    boot()
    for n <- ~w(a b c), do: {:ok, _} = GenAgentServer.start_agent(n)

    root = running_job("a")
    assert lineage(root) == %{"parent_job" => nil, "root_job" => nil, "depth" => 0}

    {:ok, child} = GenAgentServer.submit("b", "slow:2000", parent_job: root)
    assert lineage(child) == %{"parent_job" => root, "root_job" => root, "depth" => 1}

    wait_until(fn -> match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(child)) end)
    {:ok, grandchild} = GenAgentServer.submit("c", "hi", parent_job: child)
    assert lineage(grandchild) == %{"parent_job" => child, "root_job" => root, "depth" => 2}

    # run takes the same option; the throwaway agent's job carries lineage.
    {:ok, sub} = GenAgentServer.run("hi", persona: "p", parent_job: root)
    assert lineage(sub) == %{"parent_job" => root, "root_job" => root, "depth" => 1}
    assert {:ok, %{"status" => "completed", "depth" => 1}} = GenAgentServer.await(sub, 5_000)

    # Lineage is returned by list reads too.
    assert Enum.find(GenAgentServer.list_jobs(), &(&1["id"] == grandchild))["root_job"] == root
  end

  test "the parent must exist and be running" do
    boot(max_concurrent: 1)
    for n <- ~w(a b), do: {:ok, _} = GenAgentServer.start_agent(n)

    assert {:error, {:invalid_parent_job, :unknown}} =
             GenAgentServer.submit("a", "hi", parent_job: "job_nope")

    assert {:error, {:invalid_parent_job, :unknown}} =
             GenAgentServer.submit("a", "hi", parent_job: 123)

    {:ok, done} =
      GenAgentServer.ask("a", "hi", timeout: 5_000) |> then(fn {:ok, j} -> {:ok, j["id"]} end)

    assert {:error, {:invalid_parent_job, :not_running}} =
             GenAgentServer.submit("b", "hi", parent_job: done)

    # With one slot, the second job stays queued: a queued job cannot delegate.
    running = running_job("a")
    {:ok, queued} = GenAgentServer.submit("b", "hi")
    assert {:ok, %{"status" => "queued"}} = GenAgentServer.get_job(queued)

    assert {:error, {:invalid_parent_job, :not_running}} =
             GenAgentServer.submit("a", "hi", parent_job: queued)

    # run refuses a bad parent before it starts a throwaway agent.
    before = length(GenAgentServer.list_agents())

    assert {:error, {:invalid_parent_job, :unknown}} =
             GenAgentServer.run("hi", persona: "p", parent_job: "job_nope")

    assert length(GenAgentServer.list_agents()) == before
    GenAgentServer.cancel(running)
  end

  test "depth and fan-out limits refuse further delegation" do
    boot(max_delegation_depth: 1, max_delegation_children: 2)
    for n <- ~w(a b c d e), do: {:ok, _} = GenAgentServer.start_agent(n)

    root = running_job("a")
    {:ok, child} = GenAgentServer.submit("b", "slow:2000", parent_job: root)
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(child)) end)

    assert {:error, {:delegation_limit, :depth, 1}} =
             GenAgentServer.submit("c", "hi", parent_job: child)

    {:ok, _} = GenAgentServer.submit("d", "hi", parent_job: root)

    assert {:error, {:delegation_limit, :children, 2}} =
             GenAgentServer.submit("e", "hi", parent_job: root)

    # Refused attempts do not count, and top-level jobs are never limited.
    assert {:ok, _} = GenAgentServer.submit("e", "hi")
  end

  @tag :tmp_dir
  test "concurrent scoped runs share a durable parent's fan-out limit", %{tmp_dir: dir} do
    store = {GenAgentServer.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    boot(job_store: store, max_concurrent: 1, max_delegation_children: 2)
    {:ok, _} = GenAgentServer.start_agent("lead")

    {:ok, scope} =
      GenAgentServer.Scope.new("lead-runner", %{"personas" => ["p"], "session_agent" => "lead"})

    Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
    {:ok, parent} = GenAgentServer.submit("lead", "block:fanout")
    assert_receive {:backend_turn_started, "fanout", _}, 2_000

    replies =
      1..8
      |> Task.async_stream(
        fn _ -> GenAgentServer.run("child", persona: "p", scope: scope) end,
        max_concurrency: 8,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, reply} -> reply end)

    {accepted, refused} = Enum.split_with(replies, &match?({:ok, _}, &1))
    assert length(accepted) == 2
    assert refused == List.duplicate({:error, {:delegation_limit, :children, 2}}, 6)

    child_agents =
      for {:ok, child} <- accepted do
        assert {:ok,
                %{
                  "agent" => name,
                  "status" => "queued",
                  "parent_job" => ^parent,
                  "root_job" => ^parent,
                  "depth" => 1
                }} = GenAgentServer.get_job(child)

        name
      end

    assert Enum.sort(GenAgentServer.list_agents() |> Enum.map(& &1["name"])) ==
             Enum.sort(["lead" | child_agents])

    assert {:ok, _} = GenAgentServer.cancel(parent)
    assert {:ok, %{"status" => "interrupted"}} = GenAgentServer.await(parent, 5_000)

    for {:ok, child} <- accepted do
      assert {:ok, %{"status" => "completed", "parent_job" => ^parent}} =
               GenAgentServer.await(child, 5_000)
    end

    wait_until(fn -> Enum.map(GenAgentServer.list_agents(), & &1["name"]) == ["lead"] end)
  end

  test "limits must be non-negative integers" do
    for bad <- ["2", -1, 1.5] do
      assert {:error, _} =
               start_supervised(
                 {GenAgentServer, backends: @backends, base: @base, max_delegation_depth: bad},
                 restart: :temporary
               )
    end

    assert {:error, _} =
             start_supervised(
               {GenAgentServer, backends: @backends, base: @base, max_delegation_children: "3"},
               restart: :temporary
             )
  end

  @tag :tmp_dir
  test "job records written before lineage load as top-level jobs", %{tmp_dir: dir} do
    path = Path.join(dir, "jobs.jsonl")
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    old = %{
      "put" => %{
        "created_by" => "admin",
        "job" => %{
          "id" => "job_old",
          "agent" => "a",
          "status" => "completed",
          "progress" => %{"events" => 1, "tool_calls" => 0},
          "submitted_at" => now,
          "finished_at" => now
        }
      }
    }

    File.write!(path, JSON.encode!(old) <> "\n")
    boot(job_store: {GenAgentServer.JobStore.File, path: path})
    assert lineage("job_old") == %{"parent_job" => nil, "root_job" => nil, "depth" => 0}
  end

  test "a zero depth limit turns delegation off" do
    boot(max_delegation_depth: 0)
    for n <- ~w(a b), do: {:ok, _} = GenAgentServer.start_agent(n)
    root = running_job("a")

    assert {:error, {:delegation_limit, :depth, 0}} =
             GenAgentServer.submit("b", "hi", parent_job: root)
  end

  @tag :tmp_dir
  test "lineage is persisted with the job and survives a restart", %{tmp_dir: dir} do
    store = {GenAgentServer.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    boot(job_store: store)
    for n <- ~w(a b), do: {:ok, _} = GenAgentServer.start_agent(n)

    root = running_job("a", 500)
    {:ok, child} = GenAgentServer.submit("b", "hi", parent_job: root)
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(child, 5_000)
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(root, 5_000)

    stop_supervised!(GenAgentServer)
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    boot(job_store: store)

    assert lineage(child) == %{"parent_job" => root, "root_job" => root, "depth" => 1}
    assert lineage(root) == %{"parent_job" => nil, "root_job" => nil, "depth" => 0}
  end

  describe "over MCP" do
    setup do
      boot()
      {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

      {:ok, runner} =
        Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

      {:ok, admin: admin, runner: runner}
    end

    defp call(c, tool, args) do
      {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
      {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
    end

    test "submit and run take parent_job; reads return lineage", ctx do
      {:ok, _} = GenAgentServer.start_agent("open", runner_access: true)
      {:ok, _} = GenAgentServer.start_agent("worker", runner_access: true)
      root = running_job("open")

      assert {false,
              %{
                "job" => %{
                  "id" => child,
                  "parent_job" => ^root,
                  "root_job" => ^root,
                  "depth" => 1
                }
              }} =
               call(ctx.admin, "submit", %{
                 "agent" => "worker",
                 "prompt" => "hi",
                 "parent_job" => root,
                 "wait_seconds" => 5
               })

      assert {false, %{"job" => %{"parent_job" => ^root, "depth" => 1}}} =
               call(ctx.runner, "run", %{
                 "prompt" => "hi",
                 "persona" => "p",
                 "parent_job" => root,
                 "wait_seconds" => 5
               })

      assert {false, %{"jobs" => jobs}} = call(ctx.admin, "job_list", %{})
      assert Enum.find(jobs, &(&1["id"] == child))["root_job"] == root

      # A runner's own jobs list with their lineage.
      assert {false, %{"jobs" => runner_jobs}} = call(ctx.runner, "job_list", %{})
      assert Enum.any?(runner_jobs, &(&1["parent_job"] == root and &1["depth"] == 1))

      # The runner's metadata view of an admin-created job is unchanged.
      assert {false, %{"job" => seen}} = call(ctx.runner, "job_get", %{"job_id" => child})
      refute Map.has_key?(seen, "parent_job")
      refute Map.has_key?(seen, "result")

      assert {true, text} =
               call(ctx.admin, "submit", %{
                 "agent" => "worker",
                 "prompt" => "hi",
                 "parent_job" => "job_nope"
               })

      assert text =~ "parent_job"
    end

    test "a runner cannot name a parent on an agent it cannot reach", ctx do
      {:ok, _} = GenAgentServer.start_agent("closed")
      {:ok, _} = GenAgentServer.start_agent("open", runner_access: true)
      hidden = running_job("closed")

      assert {true, text} =
               call(ctx.runner, "submit", %{
                 "agent" => "open",
                 "prompt" => "hi",
                 "parent_job" => hidden
               })

      assert text =~ "not a job this client can see"

      assert {true, _} =
               call(ctx.runner, "run", %{
                 "prompt" => "hi",
                 "persona" => "p",
                 "parent_job" => hidden
               })

      # The admin can.
      assert {false, %{"job" => %{"parent_job" => ^hidden}}} =
               call(ctx.admin, "submit", %{
                 "agent" => "open",
                 "prompt" => "hi",
                 "parent_job" => hidden
               })
    end
  end
end
