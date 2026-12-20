defmodule GenAgentServer.RunnerViewTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.{RunnerView, Scope}

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {GenAgentServer, [backends: @backends, base: @base, personas: %{"p" => %{}}]},
      restart: :temporary
    )

    :ok
  end

  defp client(auth \\ %{role: :runner, subject: "r"}) do
    {:ok, c} = Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: auth)
    c
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp mcp_job(c, id, view \\ "full") do
    {false, %{"job" => job}} = call(c, "job_get", %{"job_id" => id, "view" => view})
    job
  end

  defp mcp_list(c, view) do
    {false, %{"jobs" => jobs}} = call(c, "job_list", %{"view" => view})
    jobs
  end

  defp by_id(list), do: Map.new(list, &{&1["id"], &1})

  test "the facade's get_job and await with actor: :runner refuse a hidden job" do
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p")
    {:ok, job} = GenAgentServer.ask("closed", "x")
    id = job["id"]

    assert {:ok, _} = GenAgentServer.get_job(id)
    assert {:error, {:unknown_job, ^id}} = GenAgentServer.get_job(id, actor: :runner)
    assert {:error, {:unknown_job, ^id}} = GenAgentServer.await(id, 100, actor: :runner)

    assert {:error, {:unknown_job, ^id}} =
             GenAgentServer.get_job(id, actor: :runner, view: :summary)

    assert {:error, {:unknown_job, ^id}} = RunnerView.get_job(id)
    assert {:error, {:unknown_job, ^id}} = RunnerView.await(id, 100)
    assert {:ok, _} = RunnerView.get_job(id, actor: :admin)
    refute id in Enum.map(RunnerView.list_jobs(), & &1["id"])
  end

  test "reads match what the plain runner token gets over MCP" do
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, admin_job} = GenAgentServer.ask("open", "admin prompt")
    {:ok, own} = GenAgentServer.submit("open", "runner prompt", actor: :runner)
    {:ok, failed} = GenAgentServer.submit("open", "fail", actor: :runner)
    for id <- [own, failed], do: {:ok, _} = GenAgentServer.await(id, 5_000)
    c = client()

    for id <- [admin_job["id"], own, failed], view <- [:full, :summary] do
      assert {:ok, job} = RunnerView.get_job(id, view: view)
      assert job == mcp_job(c, id, Atom.to_string(view))
      assert {:ok, ^job} = RunnerView.await(id, 1_000, view: view)
    end

    for view <- [:full, :summary] do
      assert by_id(RunnerView.list_jobs(view: view)) == by_id(mcp_list(c, Atom.to_string(view)))
    end

    {:ok, other} = RunnerView.get_job(admin_job["id"])
    refute Map.has_key?(other, "prompt")
    refute Map.has_key?(other, "result")

    {:ok, mine} = RunnerView.get_job(own)
    assert mine["prompt"] == "runner prompt"

    {:ok, error} = RunnerView.get_job(failed)
    assert error["status"] == "failed"
    assert is_binary(error["error"])
    assert error["error_info"] == nil
  end

  test "reads match what a scoped principal gets over MCP" do
    {:ok, scope} = Scope.new("a", %{"agents" => ["open"]})
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, admin_job} = GenAgentServer.ask("open", "admin prompt")
    {:ok, own} = GenAgentServer.submit("open", "scoped prompt", scope: scope)
    {:ok, _} = GenAgentServer.await(own, 5_000)
    c = client(%{role: :runner, subject: "principal:a", scope: scope})

    for id <- [admin_job["id"], own] do
      assert {:ok, job} = RunnerView.get_job(id, scope: scope)
      assert job == mcp_job(c, id)
    end

    assert by_id(RunnerView.list_jobs(scope: scope)) == by_id(mcp_list(c, "full"))
    {:ok, mine} = RunnerView.get_job(own, scope: scope)
    assert mine["prompt"] == "scoped prompt"
    refute Map.has_key?(elem(RunnerView.get_job(admin_job["id"], scope: scope), 1), "prompt")
  end

  test "a runner's own run stays readable after its agent is gone" do
    {false, %{"job" => %{"id" => id}}} =
      call(client(), "run", %{"persona" => "p", "prompt" => "hi", "wait_seconds" => 5})

    Process.sleep(100)
    refute Enum.any?(GenAgentServer.list_agents(), &(&1["ephemeral"] == true))
    assert {:ok, %{"prompt" => "hi"}} = RunnerView.get_job(id)
  end

  test "labels show only where the runner could read them when the job was submitted" do
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", labels: %{"t" => "x"})
    {:ok, before} = GenAgentServer.ask("a", "x")
    {:ok, _} = GenAgentServer.update_agent("a", %{"runner_access" => true})
    {:ok, later} = GenAgentServer.ask("a", "y")

    {:ok, hidden} = RunnerView.get_job(before["id"])
    refute Map.has_key?(hidden, "labels")
    assert {:ok, %{"labels" => %{"t" => "x"}}} = RunnerView.get_job(later["id"])
  end

  test "job/2 and list_entry/2 project any shape without widening it" do
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, own} = GenAgentServer.submit("open", "fail", actor: :runner)
    {:ok, _} = GenAgentServer.await(own, 5_000)
    {:ok, summary} = GenAgentServer.get_job(own, view: :summary)

    # A summary has no error keys; projecting it must not add or need them.
    projected = RunnerView.job(summary)
    refute Map.has_key?(projected, "error")
    refute Map.has_key?(projected, "error_info")

    {:ok, stored} = GenAgentServer.get_job(own)
    assert RunnerView.job(stored, actor: :admin) == stored
    assert RunnerView.list_entry(stored, actor: :admin) == RunnerView.brief(stored)
    refute Map.has_key?(RunnerView.brief(stored), "events")
  end

  test "a misnamed or unknown actor raises instead of widening the view" do
    assert_raise ArgumentError, fn -> RunnerView.job(%{"id" => "x"}, role: :runner) end
    assert_raise ArgumentError, fn -> RunnerView.job(%{"id" => "x"}, actor: :Runner) end
    assert_raise ArgumentError, fn -> RunnerView.error_text(:x, role: :admin) end
    assert_raise ArgumentError, fn -> RunnerView.get_job("x", role: :runner) end
    assert {:error, :invalid_view} = RunnerView.get_job("x", view: :brief)
    assert {:error, :invalid_view} = RunnerView.list_jobs(view: :brief)
  end

  test "a scope that is not a Scope struct raises in every RunnerView function" do
    bad = [scope: %{"agents" => ["a"]}]

    for call <- [
          fn -> RunnerView.get_job("x", bad) end,
          fn -> RunnerView.await("x", 10, bad) end,
          fn -> RunnerView.list_jobs(bad) end,
          fn -> RunnerView.job(%{"id" => "x"}, bad) end,
          fn -> RunnerView.list_entry(%{"id" => "x"}, bad) end,
          fn -> RunnerView.error_text(:x, bad) end
        ] do
      assert_raise ArgumentError, ~r/scope/, call
    end
  end

  test "error_text/2 keeps backend text from runners" do
    backend = {:backend_error, "model overloaded"}
    refute RunnerView.error_text(backend) =~ "overloaded"
    refute RunnerView.error_text(backend, actor: :runner) =~ "overloaded"
    assert RunnerView.error_text(backend, actor: :admin) =~ "overloaded"
    assert RunnerView.error_text({:unknown_job, "j1"}) =~ "j1"
    assert RunnerView.error_text(:whatever) == "request failed (request_failed)"
  end
end
