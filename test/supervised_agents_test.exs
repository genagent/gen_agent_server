defmodule GenAgentServer.SupervisedAgentsTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.{FakeBackend, Store}

  defmodule Foreign do
    @moduledoc false
    use GenAgent
    @impl true
    def init_agent(_opts), do: {:ok, [], %{}}
    @impl true
    def handle_response(_ref, _response, state), do: {:noreply, state}
  end

  @name SupervisedAgentsTest
  @opts [server: @name]

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    :ok
  end

  defp server_opts(dir) do
    [
      name: @name,
      store: {Store.File, path: Path.join(dir, "state.json")},
      backends: %{"fake" => FakeBackend},
      base: %{"backend" => "fake", "options" => %{}}
    ]
  end

  defp start(dir), do: start_supervised!({GenAgentServer, server_opts(dir)}, restart: :temporary)

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  defp healthy?(name) do
    match?({:ok, %{"name" => ^name}}, GenAgentServer.get_agent(name, @opts)) and
      not Map.has_key?(elem(GenAgentServer.get_agent(name, @opts), 1), "reason")
  end

  @tag :tmp_dir
  test "agents run under the server's own supervisor", %{tmp_dir: dir} do
    start(dir)
    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    pid = GenAgent.whereis("a")

    assert [{_, ^pid, _, _}] = DynamicSupervisor.which_children(Module.concat(@name, Agents))

    refute pid in Enum.map(
             DynamicSupervisor.which_children(GenAgent.AgentSupervisor),
             &elem(&1, 1)
           )

    # Stopping an agent through the server still works.
    assert :ok = GenAgentServer.stop_agent("a", @opts)
    assert GenAgent.whereis("a") == nil
  end

  @tag :tmp_dir
  test "an in-VM server restart stops the agents and relaunches them", %{tmp_dir: dir} do
    start(dir)
    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    {:ok, %{"result" => %{"text" => _}}} = GenAgentServer.ask("a", "hello", @opts)
    old = GenAgent.whereis("a")

    stop_supervised!(@name)
    assert GenAgent.whereis("a") == nil
    refute Process.alive?(old)

    start(dir)
    assert healthy?("a")
    refute GenAgent.whereis("a") in [nil, old]
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "again", @opts)
  end

  @tag :tmp_dir
  test "a manager crash relaunches its agents instead of quarantining them", %{tmp_dir: dir} do
    start(dir)
    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    {:ok, _} = GenAgentServer.start_agent("b", @opts)
    old = GenAgent.whereis("a")

    manager = Process.whereis(Module.concat(@name, Manager))
    Process.exit(manager, :kill)

    wait_until(fn ->
      pid = Process.whereis(Module.concat(@name, Manager))
      is_pid(pid) and pid != manager
    end)

    assert healthy?("a") and healthy?("b")
    refute Process.alive?(old)
    refute GenAgent.whereis("a") in [nil, old]
    assert length(DynamicSupervisor.which_children(Module.concat(@name, Agents))) == 2
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "hi", @opts)
  end

  @tag :tmp_dir
  test "a manager crash mid-turn and run agents: the turn ends, the agent serves again",
       %{tmp_dir: dir} do
    start_supervised!(
      {GenAgentServer, server_opts(dir) ++ [personas: %{"p" => %{}}]},
      restart: :temporary
    )

    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    {:ok, busy} = GenAgentServer.submit("a", "slow:2500", @opts)
    {:ok, sub} = GenAgentServer.run("slow:2500", [persona: "p"] ++ @opts)

    wait_until(fn ->
      Enum.all?([busy, sub], fn id ->
        match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(id, @opts))
      end)
    end)

    {:ok, %{"agent" => run_agent}} = GenAgentServer.get_job(sub, @opts)
    assert GenAgent.whereis(run_agent)
    agents = Module.concat(@name, Agents)
    assert length(DynamicSupervisor.which_children(agents)) == 2

    manager = Process.whereis(Module.concat(@name, Manager))
    Process.exit(manager, :kill)

    wait_until(fn ->
      pid = Process.whereis(Module.concat(@name, Manager))
      is_pid(pid) and pid != manager and healthy?("a")
    end)

    # The run agent is stopped and not relaunched; the persistent agent is.
    assert GenAgent.whereis(run_agent) == nil
    assert length(DynamicSupervisor.which_children(agents)) == 1
    refute run_agent in Enum.map(GenAgent.list(), &elem(&1, 0))
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "hi", @opts)

    # The in-VM restart stops every agent of the server.
    stop_supervised!(@name)
    assert GenAgent.whereis("a") == nil
  end

  @tag :tmp_dir
  test "a name taken by an agent the server does not own still quarantines", %{tmp_dir: dir} do
    start(dir)
    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    stop_supervised!(@name)

    {:ok, _} = GenAgent.start_agent(Foreign, name: "a", backend: FakeBackend)
    on_exit(fn -> GenAgent.stop("a") end)

    start(dir)
    assert {:ok, %{"reason" => reason}} = GenAgentServer.get_agent("a", @opts)
    assert inspect(reason) =~ "already"
  end
end
