defmodule GenAgentServer.MonitorTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @opts [server: __MODULE__]
  @jobs Module.concat(__MODULE__, Jobs)

  setup do
    long_name = String.duplicate("long-backend", 1_000)
    limits = Map.new(1..100, &{"unused-#{&1}", 1})
    limits = Map.merge(limits, %{"fake" => 1, long_name => 1})

    start_supervised!(
      {Server,
       name: __MODULE__,
       store: {Server.Store.Memory, []},
       backends: %{"fake" => Server.FakeBackend, "other" => Server.FakeBackend},
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{"monitor-persona" => %{"options" => %{}}},
       max_concurrent: 2,
       max_pending: :infinity,
       max_concurrent_per_backend: limits}
    )

    previous = Server.MCP.instance()
    Server.MCP.put_instance(__MODULE__)
    on_exit(fn -> Server.MCP.put_instance(previous) end)

    for {agent, backend, runner_access} <- [
          {"monitor-open", "fake", true},
          {"monitor-revoked", "fake", true},
          {"monitor-private", "fake", false},
          {"monitor-other", "other", false}
        ] do
      assert {:ok, _} =
               Server.start_agent(
                 agent,
                 @opts ++ [backend: backend, runner_access: runner_access]
               )

      on_exit(fn -> GenAgent.stop(agent) end)
    end

    :ok
  end

  test "admin sees ordered counts, bounded capacity, queue constraints and monotonic activity" do
    running = submit("monitor-open", "slow:15000")
    busy = submit("monitor-open")
    saturated = submit("monitor-private")

    assert %{
             "scope" => "admin",
             "running" => 1,
             "queued" => 2,
             "oldest_queue_age_ms" => age,
             "omitted_active_jobs" => 0,
             "active_jobs" => [
               %{
                 "id" => ^running,
                 "backend" => "fake",
                 "activity" => "waiting_for_first_event",
                 "event_count" => 0,
                 "last_event_age_ms" => nil
               },
               %{"id" => ^busy, "queue_reason" => "agent_busy", "queue_ms" => queue_age},
               %{"id" => ^saturated, "backend" => "fake", "queue_reason" => "backend_saturated"}
             ],
             "capacity" => %{
               "max_concurrent" => 2,
               "max_pending" => nil,
               "backends" =>
                 [
                   %{
                     "backend" => "fake",
                     "running" => 1,
                     "max_concurrent" => 1,
                     "saturated" => true
                   }
                   | _
                 ] = backends,
               "omitted_backends" => 82
             }
           } = Server.monitor(@opts)

    assert queue_age == age
    assert length(backends) == 20

    other = submit("monitor-other", "session-slow:15000")
    global = submit("monitor-revoked", "queued", :runner)
    observed = wait_for_event(other)

    assert %{
             "activity" => "observed_activity",
             "backend" => "other",
             "event_count" => count,
             "last_event_age_ms" => last
           } = observed

    assert count > 0 and last >= 0

    snapshot = Server.monitor(@opts)
    assert %{"queue_reason" => "global_limit"} = entry(snapshot, global)

    for job <- snapshot["active_jobs"] do
      assert job["elapsed_ms"] >= job["queue_ms"]
      assert job["queue_ms"] >= 0
    end

    # Model the scheduler's state between a target DOWN and replacement.
    :sys.replace_state(@jobs, fn state ->
      put_in(state.targets["monitor-revoked"].pid, :restarting)
    end)

    assert %{"queue_reason" => "unavailable"} = entry(Server.monitor(@opts), global)

    assert %{
             "queued" => 1,
             "active_jobs" => [%{"id" => ^global, "queue_ms" => held}],
             "oldest_queue_age_ms" => oldest
           } = Server.monitor(@opts ++ [role: :runner])

    assert held == oldest
    encoded = JSON.encode!(snapshot)
    assert byte_size(encoded) < 5_000

    for private <-
          ~w(prompt private-label session_id sess- last_activity tool_calls path result) ++
            ["\"error\""] do
      refute encoded =~ private
    end
  end

  test "runner filters before counts, ages, ordering and limit; MCP uses trusted context" do
    completed = submit("monitor-open", "done", :runner)
    failed = submit("monitor-open", "fail", :runner)
    hidden_terminal = submit("monitor-open", "done")
    revoked_terminal = submit("monitor-revoked", "done", :runner)

    for {id, status} <- [
          {completed, "completed"},
          {failed, "failed"},
          {hidden_terminal, "completed"},
          {revoked_terminal, "completed"}
        ] do
      assert {:ok, %{"status" => ^status}} = Server.await(id, 5_000, @opts)
    end

    revoked = submit("monitor-revoked", "slow:15000", :runner)
    hidden = submit("monitor-open")
    visible = submit("monitor-open", "visible", :runner)
    later = submit("monitor-open", "later", :runner)

    :sys.replace_state(@jobs, fn state ->
      put_in(state.targets["monitor-revoked"].runner_access, false)
    end)

    assert {:ok, runner} =
             Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    assert {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())

    on_exit(fn ->
      Snodo.Client.close(runner)
      Snodo.Client.close(admin)
    end)

    assert {:ok, %{"isError" => false, "structuredContent" => snapshot}} =
             Snodo.Client.call_tool(runner, "monitor", %{"limit" => 1})

    assert %{
             "scope" => "runner",
             "running" => 0,
             "queued" => 2,
             "oldest_queue_age_ms" => age,
             "active_jobs" => [%{"id" => ^visible, "queue_ms" => queue_age} = job],
             "omitted_active_jobs" => 1,
             "retained_terminal" => %{
               "completed" => 1,
               "failed" => 1,
               "cancelled" => 0,
               "interrupted" => 0
             }
           } = snapshot

    assert queue_age == age

    assert Enum.sort(Map.keys(job)) ==
             ~w(elapsed_ms event_count id last_event_age_ms queue_ms status)

    refute Map.has_key?(snapshot, "capacity")

    assert {:ok, %{"isError" => false, "structuredContent" => admin_snapshot}} =
             Snodo.Client.call_tool(admin, "monitor", %{})

    assert %{
             "scope" => "admin",
             "running" => 1,
             "queued" => 3,
             "active_jobs" => [%{"id" => ^revoked}, %{"id" => ^hidden} | _],
             "retained_terminal" => %{"completed" => 3}
           } = admin_snapshot

    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(visible, @opts)

    assert %{
             "queued" => 1,
             "active_jobs" => [%{"id" => ^later}],
             "retained_terminal" => %{"cancelled" => 1}
           } = Server.monitor(@opts ++ [role: :runner])
  end

  test "sample backend comes from inflight or the matching current target and is bounded" do
    running = submit("monitor-open", "slow:15000", :runner)
    other_running = submit("monitor-other", "slow:15000")
    fake_queued = submit("monitor-revoked")
    queued = submit("monitor-private")

    # Model a target backend change while the original backend has the slot.
    :sys.replace_state(@jobs, fn state ->
      state
      |> put_in([:targets, "monitor-open", :backend], "other")
      |> put_in([:targets, "monitor-private", :backend], "other")
      |> put_in([:backend_limits, "other"], 1)
      |> Map.put(:limit, 3)
    end)

    snapshot = Server.monitor(@opts)
    assert %{"backend" => "fake"} = entry(snapshot, running)
    assert %{"backend" => "other"} = entry(snapshot, other_running)

    assert %{"backend" => "fake", "queue_reason" => "backend_saturated"} =
             entry(snapshot, fake_queued)

    assert %{"backend" => "other", "queue_reason" => "backend_saturated"} =
             entry(snapshot, queued)

    refute Map.has_key?(entry(Server.monitor(@opts ++ [role: :runner]), running), "backend")

    for name <- [String.duplicate("a", 65), <<255>>] do
      :sys.replace_state(@jobs, fn state ->
        state
        |> put_in([:inflight, running], name)
        |> put_in([:targets, "monitor-private", :backend], name)
      end)

      snapshot = Server.monitor(@opts)
      assert %{"backend" => nil} = entry(snapshot, running)
      assert %{"backend" => nil} = entry(snapshot, queued)
      assert is_binary(JSON.encode!(snapshot))
    end

    :sys.replace_state(@jobs, fn state ->
      put_in(state.targets["monitor-private"].incarnation, :replacement)
    end)

    assert %{"backend" => nil, "queue_reason" => "unavailable"} =
             entry(Server.monitor(@opts), queued)
  end

  test "named terminal counts disappear on revocation and stay hidden after removal and reuse" do
    named = submit("monitor-revoked", "done", :runner)
    # A submission flag cannot turn a named target into a disposed run.
    assert {:ok, tagged} =
             Server.submit("monitor-revoked", "done", @opts ++ [actor: :runner, ephemeral: true])

    for id <- [named, tagged] do
      assert {:ok, %{"status" => "completed"}} = Server.await(id, 5_000, @opts)
    end

    assert runner_completed() == 2

    assert {:ok, _} = Server.update_agent("monitor-revoked", %{"runner_access" => false}, @opts)
    wait_for_target("monitor-revoked", &match?(%{runner_access: false}, &1))
    assert runner_completed() == 0

    # Updating a grant keeps the same target incarnation.
    assert {:ok, _} = Server.update_agent("monitor-revoked", %{"runner_access" => true}, @opts)
    wait_for_target("monitor-revoked", &match?(%{runner_access: true}, &1))
    assert runner_completed() == 2

    assert :ok = Server.stop_agent("monitor-revoked", @opts)
    wait_for_target("monitor-revoked", &is_nil/1)
    assert runner_completed() == 0

    assert {:ok, _} = Server.start_agent("monitor-revoked", @opts ++ [runner_access: true])
    wait_for_target("monitor-revoked", &match?(%{runner_access: true}, &1))
    assert runner_completed() == 0
    assert Server.monitor(@opts)["retained_terminal"]["completed"] == 2
  end

  test "runner-created ephemeral terminal counts survive automatic disposal" do
    assert {:ok, id} =
             Server.run("done", @opts ++ [actor: :runner, persona: "monitor-persona"])

    assert {:ok, %{"status" => "completed", "agent" => agent}} = Server.await(id, 5_000, @opts)
    wait_for_target(agent, &is_nil/1)
    assert runner_completed() == 1
  end

  test "validates limits and caps even a full active sample" do
    running = submit("monitor-open", "slow:15000")
    queued = for _ <- 1..60, do: submit("monitor-open")

    for bad <- [nil, false, :unknown, "unrecognized", "admin"] do
      assert {:error, :invalid_role} = Server.monitor(@opts ++ [role: bad])
    end

    for bad <- [nil, false, "10", 1.0, 0, -1, 51] do
      assert {:error, :invalid_limit} = Server.monitor(@opts ++ [limit: bad])
    end

    assert {:ok, %Snodo.Result{kind: :error}} =
             Server.MCP.Tools.Monitor.call(%{"limit" => 51}, %{})

    assert %{"active_jobs" => default, "omitted_active_jobs" => 51} = Server.monitor(@opts)

    assert %{"active_jobs" => largest, "omitted_active_jobs" => 11} =
             snapshot = Server.monitor(@opts ++ [limit: 50])

    assert Enum.map(default, & &1["id"]) == Enum.take([running | queued], 10)
    assert Enum.map(largest, & &1["id"]) == Enum.take([running | queued], 50)
    assert byte_size(JSON.encode!(snapshot)) < 16_000
  end

  defp submit(agent, prompt \\ "private-prompt", actor \\ :admin) do
    assert {:ok, id} =
             Server.submit(agent, prompt, @opts ++ [actor: actor, label: "private-label"])

    id
  end

  defp entry(snapshot, id), do: Enum.find(snapshot["active_jobs"], &(&1["id"] == id))

  defp runner_completed do
    Server.monitor(@opts ++ [role: :runner])["retained_terminal"]["completed"]
  end

  defp wait_for_target(agent, predicate, attempts \\ 100)

  defp wait_for_target(agent, _predicate, 0), do: flunk("unexpected target for #{agent}")

  defp wait_for_target(agent, predicate, attempts) do
    state = :sys.get_state(@jobs)

    unless predicate.(state.targets[agent]) do
      Process.sleep(10)
      wait_for_target(agent, predicate, attempts - 1)
    end
  end

  defp wait_for_event(id, attempts \\ 100)

  defp wait_for_event(id, 0), do: flunk("no event observed for #{id}")

  defp wait_for_event(id, attempts) do
    case entry(Server.monitor(@opts), id) do
      %{"activity" => "observed_activity"} = observed ->
        observed

      _ ->
        Process.sleep(10)
        wait_for_event(id, attempts - 1)
    end
  end
end
