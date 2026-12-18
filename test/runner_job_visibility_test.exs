defmodule GenAgentServer.RunnerJobVisibilityTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.Scope

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    :ok
  end

  defp boot(extra \\ []) do
    start_supervised!(
      {GenAgentServer, [backends: @backends, base: @base, personas: %{"p" => %{}}] ++ extra},
      restart: :temporary
    )
  end

  defp client(auth) do
    {:ok, c} = Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: auth)
    c
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp listed(c, args \\ %{}) do
    {false, %{"jobs" => jobs}} = call(c, "job_list", args)
    Enum.map(jobs, & &1["id"])
  end

  defp wait_until(fun, tries \\ 150) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  test "by default the runner sees jobs of agents open to it now, and its own runs" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p")
    {:ok, open_job} = GenAgentServer.ask("open", "one")
    {:ok, closed_job} = GenAgentServer.ask("closed", "two")
    runner = client(%{role: :runner, subject: "r"})

    {false, %{"job" => %{"id" => run_id}}} =
      call(runner, "run", %{"persona" => "p", "prompt" => "hi"})

    {false, _} = call(runner, "job_wait", %{"job_id" => run_id, "wait_seconds" => 5})
    # The run's agent is disposed; its job stays visible to the runner.
    wait_until(fn -> Enum.all?(GenAgentServer.list_agents(), &(&1["ephemeral"] != true)) end)

    for view <- ["full", "summary"] do
      ids = listed(runner, %{"view" => view})
      assert open_job["id"] in ids
      assert run_id in ids
      refute closed_job["id"] in ids
    end

    assert {true, _} = call(runner, "job_get", %{"job_id" => closed_job["id"]})
    assert {false, _} = call(runner, "job_get", %{"job_id" => open_job["id"]})
    assert GenAgentServer.job_hidden_from_runners?(closed_job["id"])
    refute GenAgentServer.job_hidden_from_runners?(open_job["id"])
    refute GenAgentServer.job_hidden_from_runners?(run_id)

    assert ids_of(GenAgentServer.list_jobs(actor: :runner)) |> Enum.sort() ==
             Enum.sort([open_job["id"], run_id])
  end

  test "closing an agent or recreating it hides its earlier jobs" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", runner_access: true)
    {:ok, _} = GenAgentServer.start_agent("b", persona: "p", runner_access: true)
    {:ok, a_job} = GenAgentServer.ask("a", "one")
    {:ok, b_job} = GenAgentServer.ask("b", "two")
    runner = client(%{role: :runner, subject: "r"})
    assert a_job["id"] in listed(runner)

    {:ok, _} = GenAgentServer.update_agent("a", %{"runner_access" => false})
    refute a_job["id"] in listed(runner)

    # A new agent under the same name is a new launch: the old job stays hidden.
    :ok = ok(GenAgentServer.stop_agent("b"))
    {:ok, _} = GenAgentServer.start_agent("b", persona: "p", runner_access: true)
    refute b_job["id"] in listed(runner)
  end

  test "job_cancel follows the rule, over MCP and in-VM" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p")
    {:ok, _} = GenAgentServer.start_agent("b", persona: "p", runner_access: true)
    {:ok, closed_job} = GenAgentServer.ask("closed", "one")
    {:ok, b_job} = GenAgentServer.ask("b", "two")
    :ok = ok(GenAgentServer.stop_agent("b"))
    {:ok, _} = GenAgentServer.start_agent("b", persona: "p", runner_access: true)
    runner = client(%{role: :runner, subject: "r"})

    for id <- [closed_job["id"], b_job["id"]] do
      assert {true, _} = call(runner, "job_cancel", %{"job_id" => id})
      assert {:error, {:unknown_job, ^id}} = GenAgentServer.cancel(id, actor: :runner)
    end
  end

  test "the runner token's own jobs stay visible after their agent is closed" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", runner_access: true)
    runner = client(%{role: :runner, subject: "r"})

    {false, %{"job" => own}} =
      call(runner, "submit", %{"agent" => "a", "prompt" => "x", "wait_seconds" => 5})

    {:ok, admin_job} = GenAgentServer.ask("a", "y")
    {:ok, _} = GenAgentServer.update_agent("a", %{"runner_access" => false})
    ids = listed(runner)
    assert own["id"] in ids
    refute admin_job["id"] in ids
    assert {false, _} = call(runner, "job_cancel", %{"job_id" => own["id"]})
  end

  test "a lineage link to a job hidden since reads as null" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("p", persona: "p", runner_access: true)
    {:ok, _} = GenAgentServer.start_agent("c", persona: "p", runner_access: true)
    {:ok, parent} = GenAgentServer.submit("p", "slow:1500")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(parent)) end)
    runner = client(%{role: :runner, subject: "r"})

    {false, %{"job" => child}} =
      call(runner, "submit", %{
        "agent" => "c",
        "prompt" => "x",
        "parent_job" => parent,
        "wait_seconds" => 5
      })

    assert child["parent_job"] == parent
    {:ok, _} = GenAgentServer.await(parent, 5000)
    {:ok, _} = GenAgentServer.update_agent("p", %{"runner_access" => false})
    {false, %{"job" => seen}} = call(runner, "job_get", %{"job_id" => child["id"]})
    assert seen["parent_job"] == nil

    {false, %{"jobs" => entries}} = call(runner, "job_list", %{})
    assert [%{"parent_job" => nil}] = Enum.filter(entries, &(&1["id"] == child["id"]))
  end

  test "a label filter narrows only what the rule already shows" do
    boot()

    {:ok, _} =
      GenAgentServer.start_agent("open", persona: "p", runner_access: true, labels: %{"t" => "x"})

    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p", labels: %{"t" => "x"})
    {:ok, open_job} = GenAgentServer.ask("open", "one")
    {:ok, _} = GenAgentServer.ask("closed", "two")
    runner = client(%{role: :runner, subject: "r"})
    assert listed(runner, %{"labels" => %{"t" => "x"}}) == [open_job["id"]]
  end

  @tag :tmp_dir
  test "with a durable agent store, history stays visible across a restart", %{tmp_dir: dir} do
    opts = [
      store: {GenAgentServer.Store.File, path: Path.join(dir, "agents.json")},
      job_store: {GenAgentServer.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    ]

    boot(opts)
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, job} = GenAgentServer.ask("open", "one")
    stop_supervised!(GenAgentServer)
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    boot(opts)
    refute GenAgentServer.job_hidden_from_runners?(job["id"])
  end

  test "a named instance keeps its own setting" do
    boot()

    start_supervised!(
      {GenAgentServer,
       [
         name: Other,
         backends: @backends,
         base: @base,
         personas: %{"p" => %{}},
         runner_job_visibility: :all
       ]},
      id: :other,
      restart: :temporary
    )

    {:ok, _} = GenAgentServer.start_agent("c1", persona: "p", server: Other)
    {:ok, other_job} = GenAgentServer.ask("c1", "x", server: Other)
    {:ok, _} = GenAgentServer.start_agent("c2", persona: "p")
    {:ok, default_job} = GenAgentServer.ask("c2", "x")
    refute GenAgentServer.job_hidden_from_runners?(other_job["id"], server: Other)
    assert GenAgentServer.job_hidden_from_runners?(default_job["id"])
  end

  test "runner_job_visibility: :all keeps the earlier behaviour" do
    boot(runner_job_visibility: :all)
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p")
    {:ok, closed_job} = GenAgentServer.ask("closed", "two")
    runner = client(%{role: :runner, subject: "r"})
    assert closed_job["id"] in listed(runner)
    {false, %{"job" => seen}} = call(runner, "job_get", %{"job_id" => closed_job["id"]})
    refute Map.has_key?(seen, "prompt")
  end

  test "an invalid runner_job_visibility refuses to start" do
    assert {:error, _} =
             start_supervised(
               {GenAgentServer, backends: @backends, base: @base, runner_job_visibility: :some},
               restart: :temporary
             )
  end

  test "scoped principals follow their scope, not this option" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("mine", persona: "p", runner_access: true)
    {:ok, scope} = Scope.new("a", %{"agents" => ["mine"], "personas" => ["p"]})
    a = client(%{role: :runner, subject: "principal:a", scope: scope})

    {false, %{"job" => %{"id" => run_id}}} =
      call(a, "run", %{"persona" => "p", "prompt" => "hi"})

    {false, _} = call(a, "job_wait", %{"job_id" => run_id, "wait_seconds" => 5})
    {false, %{"job" => own}} = call(a, "submit", %{"agent" => "mine", "prompt" => "x"})
    ids = listed(a)
    assert own["id"] in ids
    assert run_id in ids

    # The principal's run, once its agent is gone, is not the plain runner's.
    wait_until(fn -> Enum.all?(GenAgentServer.list_agents(), &(&1["ephemeral"] != true)) end)
    refute run_id in listed(client(%{role: :runner, subject: "r"}))
  end

  defp ids_of(jobs), do: Enum.map(jobs, & &1["id"])
  defp ok({:ok, _}), do: :ok
  defp ok(:ok), do: :ok
  defp ok(other), do: other
end
