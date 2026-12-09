defmodule GenAgentServerTest do
  use ExUnit.Case, async: false

  @backends %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}}
  @base %{"backend" => "fake", "options" => %{"persona_tag" => "base"}}

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    path = Path.join(System.tmp_dir!(), "gas-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  defp boot(path, extra \\ []) do
    opts =
      Keyword.merge(
        [store: {GenAgentServer.Store.File, path: path}, backends: @backends, base: @base],
        extra
      )

    start_supervised!({GenAgentServer, opts}, restart: :temporary)
  end

  defp text(job), do: job["result"]["text"]

  describe "personas" do
    test "validated by the backend before saving", %{path: path} do
      boot(path)

      assert {:error, {:unknown_option, "frob"}} =
               GenAgentServer.put_persona("p", %{"options" => %{"frob" => 1}})

      assert {:error, {:invalid_option, :mode, "yolo"}} =
               GenAgentServer.put_persona("p", %{"options" => %{"mode" => "yolo"}})

      assert {:error, {:reserved_option, "backend"}} =
               GenAgentServer.put_persona("p", %{"options" => %{"backend" => "x"}})

      assert {:error, {:unknown_backend, "nope", _}} =
               GenAgentServer.put_persona("p", %{"backend" => "nope", "options" => %{}})

      assert {:error, {:invalid_name, "Bad!"}} =
               GenAgentServer.put_persona("Bad!", %{"options" => %{}})

      assert {:ok, %{"persona" => "loud"}} =
               GenAgentServer.put_persona("loud", %{
                 "options" => %{"mode" => "loud", "persona_tag" => "L"}
               })

      assert {:ok, %{"options" => %{"mode" => "loud"}}} = GenAgentServer.get_persona("loud")
    end

    test "layers: base <- persona <- agent; null unsets", %{path: path} do
      boot(path)

      {:ok, _} =
        GenAgentServer.put_persona("tagged", %{
          "options" => %{"persona_tag" => "P", "mode" => "loud"}
        })

      {:ok, _} = GenAgentServer.start_agent("a", persona: "tagged", options: %{"mode" => nil})

      assert {:ok, %{"effective_options" => %{"persona_tag" => "P"} = eff}} =
               GenAgentServer.get_agent("a")

      refute Map.has_key?(eff, "mode")
      assert {:ok, job} = GenAgentServer.ask("a", "hi")
      assert text(job) =~ "[P] hi"
    end

    test "per-backend base defaults apply only to that backend", %{path: path} do
      backends =
        Map.put(@backends, "fake2", %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]})

      boot(path,
        backends: backends,
        base: %{
          "backend" => "fake",
          "options" => %{"persona_tag" => "common"},
          "backends" => %{"fake" => %{"mode" => "loud"}}
        }
      )

      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.start_agent("b", backend: "fake2")

      assert {:ok, %{"effective_options" => %{"mode" => "loud", "persona_tag" => "common"}}} =
               GenAgentServer.get_agent("a")

      assert {:ok, %{"effective_options" => eff}} = GenAgentServer.get_agent("b")
      assert eff == %{"persona_tag" => "common"}
    end

    test "in-use personas cannot be deleted", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.put_persona("p", %{"options" => %{}})
      {:ok, _} = GenAgentServer.start_agent("a", persona: "p")
      assert {:error, {:persona_in_use, ["a"]}} = GenAgentServer.delete_persona("p")
      :ok = GenAgentServer.stop_agent("a")
      assert :ok = GenAgentServer.delete_persona("p")
    end
  end

  describe "jobs" do
    test "lifecycle, progress and non-destructive reads", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, id} = GenAgentServer.submit("a", "tool")
      assert {:ok, %{"status" => "completed"} = job} = GenAgentServer.await(id, 5_000)
      assert job["progress"]["tool_calls"] == 1
      assert job["result"]["usage"]["output_tokens"] == 2
      assert {:ok, ^job} = GenAgentServer.get_job(id)
      assert {:ok, ^job} = GenAgentServer.get_job(id)
      assert [%{"id" => ^id}] = GenAgentServer.list_jobs(agent: "a")
    end

    test "await times out and returns the job as it stands", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, id} = GenAgentServer.submit("a", "slow:400")
      assert {:ok, %{"status" => st}} = GenAgentServer.await(id, 50)
      assert st in ["queued", "running"]
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(id, 5_000)
    end

    test "cancel a queued job and interrupt a running one", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, running} = GenAgentServer.submit("a", "slow:2000")
      {:ok, queued} = GenAgentServer.submit("a", "after")
      Process.sleep(50)
      assert {:ok, %{"status" => "cancelled"}} = GenAgentServer.cancel(queued)
      assert {:ok, _} = GenAgentServer.cancel(running)
      assert {:ok, %{"status" => "interrupted"}} = GenAgentServer.await(running, 5_000)
      assert {:ok, %{"status" => "cancelled"}} = GenAgentServer.get_job(queued)
    end

    test "failures are reported, unknown agents rejected", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, id} = GenAgentServer.submit("a", "fail")
      assert {:ok, %{"status" => "failed", "error" => err}} = GenAgentServer.await(id, 5_000)
      assert err =~ "fake_failure"
      assert {:error, {:unknown_agent, "zzz"}} = GenAgentServer.submit("zzz", "hi")
    end

    test "terminal jobs expire", %{path: path} do
      boot(path, job_ttl_ms: 0)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, id} = GenAgentServer.ask("a", "hi") |> then(fn {:ok, j} -> {:ok, j["id"]} end)
      send(Process.whereis(GenAgentServer.Jobs), :sweep)
      Process.sleep(50)
      assert {:error, {:unknown_job, ^id}} = GenAgentServer.get_job(id)
    end
  end

  describe "run (subagents)" do
    test "ephemeral agent is disposed after its job", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.put_persona("p", %{"options" => %{"persona_tag" => "sub"}})
      {:ok, id} = GenAgentServer.run("do it", persona: "p")
      {:ok, job} = GenAgentServer.await(id, 5_000)
      assert text(job) =~ "[sub] do it"
      assert job["ephemeral"]
      Process.sleep(100)
      refute Enum.any?(GenAgentServer.list_agents(), &(&1["name"] == job["agent"]))
      # ephemeral agents are never persisted
      refute File.read!(path) =~ job["agent"]
    end

    test "parallel runs are independent", %{path: path} do
      boot(path)

      ids =
        for i <- 1..4,
            do: elem(GenAgentServer.run("slow:300", options: %{"persona_tag" => "r#{i}"}), 1)

      {us, jobs} = :timer.tc(fn -> Enum.map(ids, &elem(GenAgentServer.await(&1, 5_000), 1)) end)
      assert Enum.all?(jobs, &(&1["status"] == "completed"))
      assert us < 1_000_000, "runs should overlap, took #{div(us, 1000)}ms"
    end
  end

  describe "concurrency" do
    defp running_count, do: GenAgentServer.capacity()["running"]

    test "global limit queues excess runs and drains them", %{path: path} do
      boot(path, max_concurrent: 2)
      ids = for _ <- 1..5, do: elem(GenAgentServer.run("slow:200"), 1)
      Process.sleep(50)
      assert %{"running" => 2, "queued" => 3} = GenAgentServer.capacity()
      statuses = Enum.map(ids, &elem(GenAgentServer.get_job(&1), 1)["status"])
      assert Enum.count(statuses, &(&1 == "running")) == 2
      assert Enum.count(statuses, &(&1 == "queued")) == 3
      jobs = Enum.map(ids, &elem(GenAgentServer.await(&1, 5_000), 1))
      assert Enum.all?(jobs, &(&1["status"] == "completed"))
      assert running_count() == 0
    end

    test "per-backend limit leaves other backends unaffected", %{path: path} do
      backends =
        Map.put(@backends, "fake2", %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]})

      boot(path,
        backends: backends,
        max_concurrent: 10,
        max_concurrent_per_backend: %{"fake" => 1}
      )

      a = for _ <- 1..3, do: elem(GenAgentServer.run("slow:200"), 1)
      b = for _ <- 1..3, do: elem(GenAgentServer.run("slow:200", backend: "fake2"), 1)
      Process.sleep(50)
      assert %{"running_by_backend" => %{"fake" => 1, "fake2" => 3}} = GenAgentServer.capacity()
      Enum.each(a ++ b, &({:ok, %{"status" => "completed"}} = GenAgentServer.await(&1, 5_000)))
    end

    test "one job per agent at a time, in submission order", %{path: path} do
      boot(path, max_concurrent: 10)
      {:ok, _} = GenAgentServer.start_agent("a")
      ids = for i <- 1..3, do: elem(GenAgentServer.submit("a", "slow:5#{i}"), 1)
      Process.sleep(20)

      assert [%{"status" => "running"}, %{"status" => "queued"}, %{"status" => "queued"}] =
               Enum.map(ids, &elem(GenAgentServer.get_job(&1), 1))

      jobs = Enum.map(ids, &elem(GenAgentServer.await(&1, 5_000), 1))
      starts = Enum.map(jobs, & &1["started_at"])
      assert starts == Enum.sort(starts)
    end

    test "cancelling a job that is waiting for capacity", %{path: path} do
      boot(path, max_concurrent: 1)
      {:ok, first} = GenAgentServer.run("slow:300")
      {:ok, waiting} = GenAgentServer.run("hi")
      assert {:ok, %{"status" => "cancelled"}} = GenAgentServer.cancel(waiting)
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(first, 5_000)
      assert GenAgentServer.capacity()["queued"] == 0
      Process.sleep(100)
      # the cancelled run's ephemeral agent is disposed too
      assert Enum.all?(GenAgentServer.list_agents(), &(not &1["ephemeral"]))
    end

    test "a queued job reaches the agent after it crashes and restarts", %{path: path} do
      boot(path, max_concurrent: 1)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.start_agent("b")
      {:ok, blocker} = GenAgentServer.submit("b", "slow:300")
      {:ok, queued} = GenAgentServer.submit("a", "after-restart")
      Process.exit(GenAgent.whereis("a"), :kill)
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(blocker, 5_000)

      assert {:ok, %{"status" => "completed", "result" => %{"text" => t}}} =
               GenAgentServer.await(queued, 5_000)

      assert t =~ "after-restart"
    end

    test "fan-out beyond max_agents works for ephemeral runs", %{path: path} do
      boot(path, max_agents: 2, max_concurrent: 4)
      ids = for _ <- 1..10, do: elem(GenAgentServer.run("hi"), 1)

      assert Enum.all?(
               ids,
               &match?({:ok, %{"status" => "completed"}}, GenAgentServer.await(&1, 5_000))
             )
    end
  end

  describe "persistence and recovery" do
    test "agents and sessions survive a restart", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.ask("a", "remember-me")
      Process.sleep(50)
      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

      boot(path)

      assert [%{"name" => "a", "has_session" => true, "state" => "idle"}] =
               GenAgentServer.list_agents()

      {:ok, job} = GenAgentServer.ask("a", "second")
      assert text(job) =~ "history=1 | first=remember-me"
    end

    test "update keeps the session unless reset; bad update keeps old agent", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.ask("a", "one")
      Process.sleep(50)

      {:ok, %{"session_id" => sid}} =
        GenAgentServer.update_agent("a", %{"options" => %{"mode" => "loud"}})

      assert is_binary(sid)
      {:ok, job} = GenAgentServer.ask("a", "two")
      assert text(job) =~ "HISTORY=1"

      assert {:error, {:invalid_option, :mode, "no_such_mode_q9"}} =
               GenAgentServer.update_agent("a", %{"options" => %{"mode" => "no_such_mode_q9"}})

      assert [%{"state" => "idle"}] = GenAgentServer.list_agents()
      {:ok, %{"session_id" => nil}} = GenAgentServer.update_agent("a", %{"reset_session" => true})
      {:ok, job} = GenAgentServer.ask("a", "three")
      assert text(job) =~ "HISTORY=0"
    end

    test "a crashed agent is restarted with its session", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.ask("a", "before-crash")
      Process.sleep(50)
      pid = GenAgent.whereis("a")
      Process.exit(pid, :kill)
      Process.sleep(200)
      assert is_pid(new = GenAgent.whereis("a")) and new != pid
      {:ok, job} = GenAgentServer.ask("a", "after")
      assert text(job) =~ "first=before-crash"
    end

    test "jobs on a dying agent fail instead of hanging", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, id} = GenAgentServer.submit("a", "slow:2000")
      Process.sleep(50)
      Process.exit(GenAgent.whereis("a"), :kill)
      assert {:ok, %{"status" => "failed", "error" => err}} = GenAgentServer.await(id, 2_000)
      assert err =~ "agent_down"
    end
  end
end
