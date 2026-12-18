defmodule GenAgentServer.JobLabelsTest do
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

  defp client(nil) do
    {:ok, c} = Snodo.Client.direct(GenAgentServer.MCP.runtime())
    c
  end

  defp client(auth) do
    {:ok, c} = Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: auth)
    c
  end

  defp principal(name, config) do
    {:ok, scope} = Scope.new(name, config)
    client(%{role: :runner, subject: "principal:" <> name, scope: scope})
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp ids(%{"jobs" => list}), do: ids(list)
  defp ids(list), do: Enum.map(list, & &1["id"])

  defp mcp_ids(c, args) do
    {false, result} = call(c, "job_list", args)
    ids(result)
  end

  test "a job keeps the labels its agent had when it was submitted" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", labels: %{team: "x"})
    {:ok, first} = GenAgentServer.ask("a", "one")
    assert first["labels"] == %{"team" => "x"}

    {:ok, _} = GenAgentServer.update_agent("a", %{"labels" => %{"team" => "y"}})
    {:ok, second} = GenAgentServer.ask("a", "two")

    assert {:ok, %{"labels" => %{"team" => "x"}}} = GenAgentServer.get_job(first["id"])
    assert second["labels"] == %{"team" => "y"}

    assert ids(GenAgentServer.list_jobs(labels: %{team: "x"})) == [first["id"]]
    assert ids(GenAgentServer.list_jobs(labels: %{"team" => "y"})) == [second["id"]]
    assert length(GenAgentServer.list_jobs(labels: %{})) == 2

    assert ids(GenAgentServer.list_jobs(view: :summary, labels: %{"team" => "x"})) == [
             first["id"]
           ]

    assert {:error, {:invalid_labels, {:key, "bad key"}}} =
             GenAgentServer.list_jobs(labels: %{"bad key" => "v"})

    assert {:error, {:invalid_labels, :not_an_object}} = GenAgentServer.list_jobs(labels: "x")
  end

  test "a run agent's jobs are found by label after the agent is gone" do
    boot()
    {:ok, id} = GenAgentServer.run("hi", persona: "p", labels: %{"task" => "t1"})
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(id, 5_000)

    wait = fn f, n ->
      if GenAgentServer.list_agents(labels: %{"task" => "t1"}) == [] or n == 0,
        do: :ok,
        else: Process.sleep(20) && f.(f, n - 1)
    end

    wait.(wait, 150)
    assert GenAgentServer.list_agents(labels: %{"task" => "t1"}) == []
    assert ids(GenAgentServer.list_jobs(labels: %{"task" => "t1"})) == [id]
    assert {:ok, %{"labels" => %{"task" => "t1"}}} = GenAgentServer.get_job(id)
  end

  test "job changes carry the job's labels" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", labels: %{team: "x"})
    %{"cursor" => cursor} = GenAgentServer.job_changes()
    {:ok, job} = GenAgentServer.ask("a", "one")

    assert %{"changes" => changes} = GenAgentServer.job_changes(cursor: cursor)
    assert Enum.all?(changes, &(&1["labels"] == %{"team" => "x"} and &1["id"] == job["id"]))
    assert length(changes) == 3
  end

  test "MCP job_list filters by labels and refuses an invalid filter" do
    boot()
    {:ok, _} = GenAgentServer.start_agent("a", persona: "p", labels: %{team: "x"})
    {:ok, _} = GenAgentServer.start_agent("b", persona: "p", labels: %{team: "y"})
    {:ok, ja} = GenAgentServer.ask("a", "one")
    {:ok, _} = GenAgentServer.ask("b", "two")
    admin = client(nil)

    assert mcp_ids(admin, %{"labels" => %{"team" => "x"}}) == [ja["id"]]
    assert mcp_ids(admin, %{"labels" => %{"team" => "x"}, "view" => "summary"}) == [ja["id"]]

    {false, %{"jobs" => [entry]}} = call(admin, "job_list", %{"labels" => %{"team" => "x"}})
    assert entry["labels"] == %{"team" => "x"}

    assert {true, msg} = call(admin, "job_list", %{"labels" => %{"bad key" => "v"}})
    assert msg =~ "label"
  end

  test "runners see and match job labels only where the agent had runner_access" do
    boot()

    {:ok, _} =
      GenAgentServer.start_agent("open", persona: "p", runner_access: true, labels: %{k: "v"})

    {:ok, _} = GenAgentServer.start_agent("closed", persona: "p", labels: %{k: "v"})
    {:ok, open_job} = GenAgentServer.ask("open", "one")
    {:ok, closed_job} = GenAgentServer.ask("closed", "two")

    # Opened to runners after the job: the job's labels stay hidden from them.
    {:ok, _} = GenAgentServer.update_agent("closed", %{"runner_access" => true})
    runner = client(%{role: :runner, subject: "r"})

    assert mcp_ids(runner, %{"labels" => %{"k" => "v"}}) == [open_job["id"]]
    assert mcp_ids(runner, %{"labels" => %{"k" => "v"}, "view" => "summary"}) == [open_job["id"]]

    assert ids(GenAgentServer.list_jobs(actor: :runner, labels: %{"k" => "v"})) == [
             open_job["id"]
           ]

    {false, %{"job" => seen}} = call(runner, "job_get", %{"job_id" => open_job["id"]})
    assert seen["labels"] == %{"k" => "v"}

    case call(runner, "job_get", %{"job_id" => closed_job["id"]}) do
      {false, %{"job" => hidden}} -> refute Map.has_key?(hidden, "labels")
      {true, _} -> :ok
    end

    for %{"id" => id} = e <- elem(call(runner, "job_list", %{}), 1)["jobs"],
        id == closed_job["id"],
        do: refute(Map.has_key?(e, "labels"))

    # The admin sees both.
    assert Enum.sort(ids(GenAgentServer.list_jobs(labels: %{"k" => "v"}))) ==
             Enum.sort([open_job["id"], closed_job["id"]])
  end

  test "a scoped principal's label filter narrows only the jobs it can see" do
    boot()

    for n <- ~w(mine other),
        do:
          {:ok, _} =
            GenAgentServer.start_agent(n, persona: "p", runner_access: true, labels: %{k: "v"})

    {:ok, mine} = GenAgentServer.ask("mine", "one")
    {:ok, _other} = GenAgentServer.ask("other", "two")
    a = principal("a", %{"agents" => ["mine"]})

    assert mcp_ids(a, %{"labels" => %{"k" => "v"}}) == [mine["id"]]
    assert mcp_ids(a, %{"labels" => %{"k" => "v"}, "view" => "summary"}) == [mine["id"]]
    {:ok, scope} = Scope.new("a", %{"agents" => ["mine"]})
    assert ids(GenAgentServer.list_jobs(scope: scope, labels: %{"k" => "v"})) == [mine["id"]]
  end

  @tag :tmp_dir
  test "labels persist with the job; jobs from before job labels carry none", %{tmp_dir: dir} do
    path = Path.join(dir, "jobs.jsonl")
    store = [job_store: {GenAgentServer.JobStore.File, path: path}]
    boot(store)

    {:ok, _} =
      GenAgentServer.start_agent("a", persona: "p", runner_access: true, labels: %{k: "v"})

    {:ok, kept} = GenAgentServer.ask("a", "one")
    {:ok, old} = GenAgentServer.ask("a", "two")
    GenAgentServer.capacity()
    :sys.get_state(GenAgentServer.JobStore.Writer)
    stop_supervised!(GenAgentServer)
    GenAgent.stop("a", GenAgentServer.Agents)

    # Rewrite one record as it was written before job labels existed.
    old_id = old["id"]

    lines =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(fn line ->
        case JSON.decode!(line) do
          %{"put" => %{"job" => %{"id" => ^old_id}} = r} ->
            r = r |> Map.delete("runner_labels") |> update_in(["job"], &Map.delete(&1, "labels"))
            JSON.encode!(%{"put" => r})

          _ ->
            line
        end
      end)

    File.write!(path, Enum.map(lines, &[&1, "\n"]))
    boot(store)

    assert {:ok, %{"labels" => %{"k" => "v"}}} = GenAgentServer.get_job(kept["id"])
    assert {:ok, %{"labels" => %{}}} = GenAgentServer.get_job(old["id"])
    assert ids(GenAgentServer.list_jobs(labels: %{"k" => "v"})) == [kept["id"]]
    assert ids(GenAgentServer.list_jobs(actor: :runner, labels: %{"k" => "v"})) == [kept["id"]]
    assert length(GenAgentServer.list_jobs(labels: %{})) == 2
  end
end
