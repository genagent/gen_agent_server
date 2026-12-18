defmodule GenAgentServer.RunnerViewTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.RunnerView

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

  defp client do
    {:ok, c} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    c
  end

  defp job_get(c, id) do
    {:ok, r} = Snodo.Client.call_tool(c, "job_get", %{"job_id" => id}, timeout: 30_000)
    r["structuredContent"]["job"]
  end

  test "get_job and await with actor: :runner refuse a job of an agent closed to runners" do
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p")
    {:ok, job} = GenAgentServer.ask("closed", "x")
    id = job["id"]

    assert {:ok, _} = GenAgentServer.get_job(id)
    assert {:error, {:unknown_job, ^id}} = GenAgentServer.get_job(id, actor: :runner)
    assert {:error, {:unknown_job, ^id}} = GenAgentServer.await(id, 100, actor: :runner)

    assert {:error, {:unknown_job, ^id}} =
             GenAgentServer.get_job(id, actor: :runner, view: :summary)
  end

  test "job/2 gives in-VM callers the projection runners get over MCP" do
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, admin_job} = GenAgentServer.ask("open", "admin prompt")
    {:ok, runner_id} = GenAgentServer.submit("open", "runner prompt", actor: :runner)
    {:ok, _} = GenAgentServer.await(runner_id, 5_000)
    c = client()

    for id <- [admin_job["id"], runner_id] do
      {:ok, job} = GenAgentServer.get_job(id, actor: :runner)
      assert RunnerView.job(job, actor: :runner) == job_get(c, id)
    end

    {:ok, stored} = GenAgentServer.get_job(admin_job["id"])
    projected = RunnerView.job(stored, actor: :runner)
    refute Map.has_key?(projected, "prompt")
    refute Map.has_key?(projected, "result")
    assert projected["status"] == stored["status"]
    assert RunnerView.job(stored) == stored
    assert RunnerView.job(stored, actor: :admin) == stored

    {:ok, own} = GenAgentServer.get_job(runner_id)
    assert RunnerView.job(own, actor: :runner)["prompt"] == "runner prompt"
  end

  test "list_entry/2 is the compact shape, reduced the same way" do
    {:ok, _} = GenAgentServer.start_agent("open", persona: "p", runner_access: true)
    {:ok, job} = GenAgentServer.ask("open", "admin prompt")
    {:ok, stored} = GenAgentServer.get_job(job["id"])

    assert RunnerView.list_entry(stored) == RunnerView.brief(stored)
    refute Map.has_key?(RunnerView.list_entry(stored, actor: :runner), "prompt")
    refute Map.has_key?(RunnerView.brief(stored), "events")
  end

  test "error_text/2 keeps backend text from runners" do
    secret = {:backend_error, "model overloaded"}
    refute RunnerView.error_text(secret, actor: :runner) =~ "overloaded"
    assert RunnerView.error_text(secret) =~ "overloaded"
    assert RunnerView.error_text({:unknown_job, "j1"}, actor: :runner) =~ "j1"
    assert RunnerView.error_text(:whatever, actor: :runner) == "request failed (request_failed)"
  end
end
