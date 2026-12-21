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

  for store <- [:memory, :file] do
    @tag :tmp_dir
    test "a manager crash ends turns and relaunches the saved agent with #{store} jobs",
         %{tmp_dir: dir} do
      assert_crash_recovery(unquote(store), dir)
    end
  end

  defp assert_crash_recovery(store, dir) do
    opts = server_opts(dir) ++ [personas: %{"p" => %{}}]

    opts =
      if store == :file do
        opts ++ [job_store: {GenAgentServer.JobStore.File, path: Path.join(dir, "jobs.jsonl")}]
      else
        opts
      end

    start_supervised!({GenAgentServer, opts}, restart: :temporary)

    Process.register(self(), FakeBackend.TurnObserver)
    {:ok, _} = GenAgentServer.start_agent("a", @opts)
    {:ok, busy} = GenAgentServer.submit("a", "block:saved", @opts)
    {:ok, sub} = GenAgentServer.run("block:run", [persona: "p"] ++ @opts)

    assert_receive {:backend_turn_started, "saved", saved_turn}, 2_000
    assert_receive {:backend_turn_started, "run", run_turn}, 2_000
    saved_monitor = Process.monitor(saved_turn)
    run_monitor = Process.monitor(run_turn)

    wait_until(fn ->
      Enum.all?([busy, sub], fn id ->
        match?({:ok, %{"status" => "running"}}, GenAgentServer.get_job(id, @opts))
      end)
    end)

    started =
      for id <- [busy, sub] do
        assert {:ok, %{"started_at" => started_at}} = GenAgentServer.get_job(id, @opts)
        assert is_binary(started_at)
        {id, started_at}
      end

    {:ok, %{"agent" => run_agent}} = GenAgentServer.get_job(sub, @opts)
    assert GenAgent.whereis(run_agent)
    agents = Module.concat(@name, Agents)
    assert length(DynamicSupervisor.which_children(agents)) == 2

    manager = Process.whereis(Module.concat(@name, Manager))
    jobs = Module.concat(@name, Jobs)
    old_jobs = Process.whereis(jobs)
    Process.exit(manager, :kill)

    wait_until(fn ->
      pid = Process.whereis(jobs)
      is_pid(pid) and pid != old_jobs
    end)

    assert_receive {:DOWN, ^saved_monitor, :process, ^saved_turn, _}, 2_000
    assert_receive {:DOWN, ^run_monitor, :process, ^run_turn, _}, 2_000

    if store == :file do
      for {id, started_at} <- started do
        assert {:ok, %{"status" => "lost", "error" => "lost", "started_at" => ^started_at}} =
                 GenAgentServer.await(id, 1_000, @opts)
      end
    end

    # The run agent is stopped and the saved agent can serve work again.
    assert healthy?("a")
    assert GenAgent.whereis(run_agent) == nil
    assert length(DynamicSupervisor.which_children(agents)) == 1
    refute run_agent in Enum.map(GenAgent.list(), &elem(&1, 0))
    assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "hi", @opts)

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
