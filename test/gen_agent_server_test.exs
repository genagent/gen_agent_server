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
      assert GenAgentServer.usage()["total"]["jobs"] == %{"cancelled" => 1, "interrupted" => 1}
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
      assert GenAgentServer.usage()["total"]["jobs"] == %{"completed" => 1}
    end
  end

  describe "usage" do
    test "totals and intersecting filters across agents, personas and backends", %{path: path} do
      boot(path, backends: Map.put(@backends, "other", @backends["fake"]))
      {:ok, _} = GenAgentServer.put_persona("p", %{})
      {:ok, _} = GenAgentServer.put_persona("q", %{"backend" => "other"})
      {:ok, _} = GenAgentServer.start_agent("a", persona: "p")
      {:ok, _} = GenAgentServer.start_agent("b", persona: "q")

      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "priced")
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "hi")
      assert {:ok, %{"status" => "failed"}} = GenAgentServer.ask("b", "fail")

      assert %{
               "agents" => %{"a" => a, "b" => b},
               "personas" => %{"p" => a, "q" => b},
               "backends" => %{"fake" => a, "other" => b},
               "total" => %{
                 "jobs" => %{"completed" => 2, "failed" => 1},
                 "turns" => 3,
                 "input_tokens" => 3,
                 "output_tokens" => 6,
                 "cached_input_tokens" => 3,
                 "cache_write_input_tokens" => 4,
                 "cost_usd" => 0.125
               }
             } = GenAgentServer.usage()

      for opts <- [[agent: "a"], [persona: "p"], [backend: "fake"]] do
        assert GenAgentServer.usage(opts) == %{
                 "agents" => %{"a" => a},
                 "personas" => %{"p" => a},
                 "backends" => %{"fake" => a},
                 "total" => a
               }
      end

      assert %{"agents" => %{}, "total" => %{"jobs" => %{}, "turns" => 0}} =
               GenAgentServer.usage(agent: "a", backend: "other")
    end

    test "a struct error settles without restarting Jobs", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      jobs = Process.whereis(GenAgentServer.Jobs)

      assert {:ok,
              %{
                "status" => "failed",
                "result" => nil,
                "usage" => %{"input_tokens" => 1},
                "cost_usd" => nil,
                "error" => error
              }} = GenAgentServer.ask("a", "struct-error")

      assert error =~ "fake struct error"
      assert Process.whereis(GenAgentServer.Jobs) == jobs
      assert GenAgentServer.usage()["total"]["cost_usd"] == nil
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "hi")
    end

    test "failed jobs report Claude-shaped cache usage and cost without a result", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")

      assert {:ok,
              %{
                "status" => "failed",
                "result" => nil,
                "cost_usd" => 0.125,
                "usage" => %{
                  "input_tokens" => 1,
                  "output_tokens" => 2,
                  "cache_read_input_tokens" => 3,
                  "cache_creation_input_tokens" => 4
                }
              }} = GenAgentServer.ask("a", "priced-failure")

      assert %{
               "jobs" => %{"failed" => 1},
               "cached_input_tokens" => 3,
               "cache_write_input_tokens" => 4,
               "cost_usd" => 0.125
             } = GenAgentServer.usage()["total"]
    end

    test "ephemeral jobs contribute without creating per-agent totals", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.put_persona("p", %{})

      for _ <- 1..2 do
        {:ok, id} = GenAgentServer.run("hi", persona: "p")
        assert {:ok, %{"agent" => agent, "status" => "completed"}} = GenAgentServer.await(id)
        assert %{"turns" => 0} = GenAgentServer.usage(agent: agent)["total"]
      end

      assert %{
               "agents" => %{},
               "personas" => %{"p" => totals},
               "backends" => %{"fake" => totals},
               "total" => totals
             } = GenAgentServer.usage()

      assert %{"jobs" => %{"completed" => 2}, "cost_usd" => nil} = totals
    end

    test "totals survive a Manager crash", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "priced")
      :ok = GenAgentServer.stop_agent("a")
      totals = GenAgentServer.usage()
      manager = Process.whereis(GenAgentServer.Manager)
      jobs = Process.whereis(GenAgentServer.Jobs)
      monitor = Process.monitor(jobs)

      Process.exit(manager, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^jobs, :shutdown}, 2_000

      assert Enum.any?(Supervisor.which_children(GenAgentServer), fn
               {GenAgentServer.Manager, pid, :worker, _} -> is_pid(pid) and pid != manager
               _ -> false
             end)

      assert GenAgentServer.usage() == totals
    end

    test "jobs emit lifecycle telemetry from Jobs and return reported cost", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.put_persona("p", %{})

      events =
        for stage <- [:submitted, :started, :finished], do: [:gen_agent_server, :job, stage]

      handler = {__MODULE__, self()}

      :ok =
        :telemetry.attach_many(handler, events, &__MODULE__.forward_telemetry/4, self())

      on_exit(fn -> :telemetry.detach(handler) end)
      jobs = Process.whereis(GenAgentServer.Jobs)

      assert {:ok, id} = GenAgentServer.run("priced", persona: "p")

      assert {:ok,
              %{
                "agent" => agent,
                "usage" => usage,
                "cost_usd" => 0.125,
                "result" => %{"usage" => usage, "cost_usd" => 0.125}
              }} = GenAgentServer.await(id, 5_000)

      assert %{
               "input_tokens" => 1,
               "output_tokens" => 2,
               "cache_read_input_tokens" => 3,
               "cache_creation_input_tokens" => 4
             } = usage

      for {event, status} <- Enum.zip(events, ["queued", "running", "completed"]) do
        assert_receive {^jobs, ^event, measurements,
                        %{
                          job_id: ^id,
                          agent: ^agent,
                          persona: "p",
                          backend: "fake",
                          status: ^status,
                          ephemeral: true
                        }}

        if status == "completed" do
          assert %{duration_ms: duration, input_tokens: 1, output_tokens: 2, cost_usd: 0.125} =
                   measurements

          assert duration >= 0
        end
      end

      refute_received {^jobs, [:gen_agent_server, :job, _], _, %{job_id: ^id}}
    end
  end

  def forward_telemetry(event, measurements, metadata, recipient),
    do: send(recipient, {self(), event, measurements, metadata})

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
      assert GenAgentServer.usage()["total"]["jobs"] == %{"completed" => 1}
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
      assert %{"jobs" => %{"failed" => 1}, "turns" => 0} = GenAgentServer.usage()["total"]
    end
  end
end
