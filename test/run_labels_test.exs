defmodule GenAgentServer.RunLabelsTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.Scope

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {GenAgentServer, backends: @backends, base: @base, personas: %{"p" => %{}}},
      restart: :temporary
    )

    :ok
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
    {scope, client(%{role: :runner, subject: "principal:" <> name, scope: scope})}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"] == true, r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp names(%{"agents" => list}), do: names(list)
  defp names(list), do: Enum.map(list, & &1["name"])

  defp running_agent(id) do
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(id)) end)
    {:ok, %{"agent" => agent}} = GenAgentServer.get_job(id)
    agent
  end

  defp wait_until(fun, tries \\ 150) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  test "Elixir run: labels are read back and filtered while the agent exists" do
    {:ok, id} = GenAgentServer.run("slow:800", persona: "p", labels: %{team: "infra"})
    agent = running_agent(id)

    assert {:ok, %{"labels" => %{"team" => "infra"}, "ephemeral" => true}} =
             GenAgentServer.get_agent(agent)

    assert agent in names(GenAgentServer.list_agents(labels: %{"team" => "infra"}))
    refute agent in names(GenAgentServer.list_agents(labels: %{"team" => "web"}))

    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(id, 5_000)
    wait_until(fn -> GenAgentServer.list_agents(labels: %{"team" => "infra"}) == [] end)
  end

  test "invalid labels are refused before anything starts" do
    before = length(GenAgent.list())

    assert {:error, {:invalid_labels, {:key, "bad key"}}} =
             GenAgentServer.run("hi", persona: "p", labels: %{"bad key" => "v"})

    assert {:error, {:invalid_labels, :too_many}} =
             GenAgentServer.run("hi", persona: "p", labels: Map.new(1..33, &{"k#{&1}", "v"}))

    assert {:error, {:invalid_labels, :not_an_object}} =
             GenAgentServer.run("hi", persona: "p", labels: "x")

    assert {:error, {:invalid_labels, {:value, "k"}}} =
             GenAgentServer.run("hi", persona: "p", labels: %{k: :atom})

    assert length(GenAgent.list()) == before
    assert GenAgentServer.list_jobs() == []
  end

  test "MCP run takes labels for admins and runners; runner errors are safe" do
    admin = client(nil)
    runner = client(%{role: :runner, subject: "r"})

    for c <- [admin, runner] do
      assert {false, %{"job" => %{"id" => id}}} =
               call(c, "run", %{
                 "prompt" => "slow:800",
                 "persona" => "p",
                 "labels" => %{"kind" => "review"},
                 "wait_seconds" => 0
               })

      agent = running_agent(id)

      assert {false, %{"labels" => %{"kind" => "review"}}} =
               call(c, "agent_get", %{"agent" => agent})

      assert {false, list} = call(c, "agent_list", %{"labels" => %{"kind" => "review"}})
      assert agent in names(list)
    end

    assert {true, text} =
             call(runner, "run", %{
               "prompt" => "hi",
               "persona" => "p",
               "labels" => %{"k" => "a\nb"}
             })

    assert text =~ "invalid value for label"
  end

  test "Scope.reaches?/3: label selectors skip run agents, ownership does not" do
    {:ok, b} = Scope.new("b", %{"agent_labels" => %{"owner" => "b"}})
    persistent = %{"runner_access" => true, "labels" => %{"owner" => "b"}}
    run = Map.put(persistent, "run", true)

    assert Scope.reaches?(b, "x", persistent)
    refute Scope.reaches?(b, "x", run)
    refute Scope.reaches?(b, "x", %{runner_access: true, labels: %{"owner" => "b"}, run: true})
    assert Scope.reaches?(b, "x", Map.put(run, "principal", "b"))
  end

  test "a run agent's labels never place it in another principal's label selector" do
    {_a, ca} = principal("a", %{"personas" => ["p"]})
    {_b, cb} = principal("b", %{"agent_labels" => %{"owner" => "b"}, "personas" => ["p"]})
    runner = client(%{role: :runner, subject: "r"})

    {:ok, _} = GenAgentServer.start_agent("b-own", runner_access: true, labels: %{owner: "b"})

    assert {false, %{"job" => %{"id" => a_job}}} =
             call(ca, "run", %{
               "prompt" => "slow:1500",
               "persona" => "p",
               "labels" => %{"owner" => "b"},
               "wait_seconds" => 0
             })

    {:ok, runner_job} =
      GenAgentServer.run("slow:1500", persona: "p", actor: :runner, labels: %{owner: "b"})

    a_agent = running_agent(a_job)
    runner_agent = running_agent(runner_job)

    # The principal that ran it reaches it, labels and filter included.
    assert {false, list} = call(ca, "agent_list", %{"labels" => %{"owner" => "b"}})
    assert names(list) == [a_agent]

    # B's selector matches its own agent only, not the run agents.
    assert {false, list} = call(cb, "agent_list", %{})
    assert names(list) == ["b-own"]

    for agent <- [a_agent, runner_agent] do
      assert {true, text} = call(cb, "agent_get", %{"agent" => agent})
      assert text =~ "unknown_agent"
      assert {true, _} = call(cb, "submit", %{"agent" => agent, "prompt" => "hi"})
    end

    assert {true, _} = call(cb, "job_get", %{"job_id" => a_job})

    # The plain runner token sees both, as before.
    assert {false, list} = call(runner, "agent_list", %{"labels" => %{"owner" => "b"}})
    assert Enum.sort(names(list)) == Enum.sort(["b-own", a_agent, runner_agent])

    # A labels update by the admin does not make a run agent selectable.
    assert {:ok, _} =
             GenAgentServer.update_agent(a_agent, %{"labels" => %{"owner" => "b", "x" => "y"}})

    assert {false, list} = call(cb, "agent_list", %{})
    assert names(list) == ["b-own"]
  end

  test "a seed cannot claim a principal or the run marker" do
    stop_supervised!(GenAgentServer)

    start_supervised!(
      {GenAgentServer,
       backends: @backends,
       base: @base,
       agents: %{
         "seeded" => %{"runner_access" => true, "principal" => "b", "run" => true}
       }},
      restart: :temporary
    )

    spec = :sys.get_state(GenAgentServer.Manager).agents["seeded"]
    refute Map.has_key?(spec, "principal")
    refute Map.has_key?(spec, "run")
  end
end
