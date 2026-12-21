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

  defp waiter_pending?(job), do: Map.has_key?(:sys.get_state(GenAgentServer.Jobs).waiters, job)

  defp await_waiter_count(job, expected, attempts \\ 100) do
    count = :sys.get_state(GenAgentServer.Jobs).waiters |> Map.get(job, %{}) |> Enum.count()

    if count != expected and attempts > 0 do
      Process.sleep(5)
      await_waiter_count(job, expected, attempts - 1)
    else
      assert count == expected
    end
  end

  defp await_reach_call(manager, caller, request, attempts \\ 200) do
    {:messages, messages} = Process.info(manager, :messages)

    queued? =
      Enum.any?(messages, &match?({:"$gen_call", {^caller, _}, ^request}, &1))

    if not queued? and attempts > 0 do
      Process.sleep(5)
      await_reach_call(manager, caller, request, attempts - 1)
    else
      assert queued?
    end
  end

  defp blocked_job(agent, opts \\ []) do
    assert {:ok, _} = GenAgentServer.start_agent(agent, opts)
    assert {:ok, id} = GenAgentServer.submit(agent, "block:" <> agent)
    assert_receive {:backend_turn_started, ^agent, _}, 1_000
    id
  end

  describe "job set waits" do
    setup %{path: path} do
      boot(path, job_ttl_ms: 0)
      Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
      :ok
    end

    test "overlapping any and all waits see jobs finish out of input order" do
      first = blocked_job("first")
      second = blocked_job("second")
      any = Task.async(fn -> GenAgentServer.await_many([first, second, first], :any, 5_000) end)
      all = Task.async(fn -> GenAgentServer.await_many([first, second], :all, 5_000) end)
      await_waiter_count(first, 2)
      await_waiter_count(second, 2)

      assert {:ok, _} = GenAgentServer.cancel(second)

      assert {:ok,
              [
                %{"id" => ^first, "status" => "running"},
                %{"id" => ^second, "status" => "interrupted"}
              ]} = Task.await(any)

      await_waiter_count(first, 1)
      await_waiter_count(second, 1)
      assert Task.yield(all, 0) == nil

      assert {:ok, _} = GenAgentServer.cancel(first)
      assert {:ok, jobs} = Task.await(all)
      assert Enum.map(jobs, & &1["status"]) == ~w(interrupted interrupted)
      assert {:ok, ^jobs} = GenAgentServer.await_many([first, second], :all, 0)
      refute waiter_pending?(first)
      refute waiter_pending?(second)
    end

    test "a terminal job satisfies any immediately and unknown jobs reject the set" do
      running = blocked_job("running")
      done = blocked_job("done")
      assert {:ok, %{"status" => "interrupted"}} = GenAgentServer.cancel(done)

      assert {:ok,
              [
                %{"id" => ^running, "status" => "running"},
                %{"id" => ^done, "status" => "interrupted"}
              ]} =
               GenAgentServer.await_many([running, done], :any, 1_000)

      assert {:error, {:unknown_job, "missing"}} =
               GenAgentServer.await_many([running, "missing"], :all, 1_000)

      assert {:error, :invalid_wait_ids} = GenAgentServer.await_many([], :all, 0)

      assert {:error, :invalid_wait_ids} =
               GenAgentServer.await_many(List.duplicate(running, 33), :all, 0)

      assert {:error, :invalid_wait_mode} = GenAgentServer.await_many([running], :some, 0)
      assert {:error, :invalid_wait_timeout} = GenAgentServer.await_many([running], :all, -1)
      refute waiter_pending?(running)
    end

    test "caller exit and timeout release every link to a job set" do
      first = blocked_job("first")
      second = blocked_job("second")

      {caller, monitor} =
        spawn_monitor(fn -> GenAgentServer.await_many([first, second], :all, 5_000) end)

      await_waiter_count(first, 1)
      await_waiter_count(second, 1)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 1_000
      await_waiter_count(first, 0)
      await_waiter_count(second, 0)

      timed = Task.async(fn -> GenAgentServer.await_many([first, second], :any, 5_000) end)
      await_waiter_count(first, 1)
      await_waiter_count(second, 1)
      [{ref, waiter}] = Map.to_list(:sys.get_state(GenAgentServer.Jobs).waiter_jobs)
      assert is_integer(Process.read_timer(waiter.timer))
      send(GenAgentServer.Jobs, {:await_timeout, ref})
      assert {:ok, [%{"status" => "running"}, %{"status" => "running"}]} = Task.await(timed)

      refute waiter_pending?(first)
      refute waiter_pending?(second)
      assert :sys.get_state(GenAgentServer.Jobs).waiter_jobs == %{}
    end

    test "expiry tears down a wait that already observed a terminal job" do
      first = blocked_job("first")
      second = blocked_job("second")
      assert {:ok, %{"status" => "interrupted"}} = GenAgentServer.cancel(first)
      wait = Task.async(fn -> GenAgentServer.await_many([first, second], :all, 5_000) end)
      await_waiter_count(second, 1)

      send(GenAgentServer.Jobs, :sweep)
      assert {:error, {:unknown_job, ^first}} = Task.await(wait)
      assert {:error, {:unknown_job, ^first}} = GenAgentServer.get_job(first)
      refute waiter_pending?(first)
      refute waiter_pending?(second)
      assert {:ok, %{"status" => "running"}} = GenAgentServer.get_job(second)
    end

    test "runner access is rechecked after waiting" do
      assert {:ok, _} = GenAgentServer.start_agent("shared", runner_access: true)
      assert {:ok, %{"id" => revoked}} = GenAgentServer.ask("shared", "terminal")
      held = blocked_job("held", runner_access: true)

      wait =
        Task.async(fn ->
          GenAgentServer.await_many([revoked, held], :all, 5_000, actor: :runner)
        end)

      await_waiter_count(held, 1)

      assert {:ok, _} = GenAgentServer.update_agent("shared", %{"runner_access" => false})
      assert {:ok, _} = GenAgentServer.cancel(held)
      assert {:error, {:unknown_job, ^revoked}} = Task.await(wait)
      refute waiter_pending?(revoked)
      refute waiter_pending?(held)
    end

    test "runner snapshots exclude a job that expires during the final reach lookup" do
      held = blocked_job("held", runner_access: true)
      assert {:ok, _} = GenAgentServer.start_agent("finished", runner_access: true)
      assert {:ok, owned} = GenAgentServer.submit("finished", "block:owned", actor: :runner)
      assert_receive {:backend_turn_started, "owned", _}, 1_000

      wait =
        Task.async(fn ->
          GenAgentServer.await_many([held, owned], :any, 5_000, actor: :runner)
        end)

      await_waiter_count(held, 1)
      manager = Process.whereis(GenAgentServer.Manager)
      :ok = :sys.suspend(manager)

      try do
        assert {:ok, _} = GenAgentServer.cancel(owned)
        await_reach_call(manager, wait.pid, :runner_incarnations)
        send(GenAgentServer.Jobs, :sweep)
        GenAgentServer.capacity()
        assert {:error, {:unknown_job, ^owned}} = GenAgentServer.get_job(owned)
      after
        :ok = :sys.resume(manager)
      end

      assert {:error, {:unknown_job, ^owned}} = Task.await(wait)
    end

    test "a scoped job and its lineage share one final reach lookup" do
      parent = blocked_job("parent", runner_access: true)
      assert {:ok, _} = GenAgentServer.start_agent("child", runner_access: true)
      assert {:ok, scope} = GenAgentServer.Scope.new("batch", %{"agents" => ["parent", "child"]})

      assert {:ok, child} =
               GenAgentServer.submit("child", "done", parent_job: parent, scope: scope)

      assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(child, 5_000)

      wait =
        Task.async(fn ->
          receive do
            :read -> GenAgentServer.RunnerView.await_many([child], :all, 0, scope: scope)
          end
        end)

      caller = wait.pid
      assert 1 = :erlang.trace(caller, true, [:send])
      send(caller, :read)

      assert {:ok, [%{"id" => ^child, "parent_job" => ^parent, "root_job" => ^parent}]} =
               Task.await(wait)

      trace = :erlang.trace_delivered(:all)
      assert_receive {:trace_delivered, :all, ^trace}, 1_000

      for _ <- 1..2 do
        assert_received {:trace, ^caller, :send,
                         {:"$gen_call", _, {:scoped_incarnations, ^scope}}, _}
      end

      refute_received {:trace, ^caller, :send, {:"$gen_call", _, {:scoped_incarnations, ^scope}},
                       _}
    end

    test "a runner wait handles the scheduler disappearing during its final reach lookup" do
      assert_wait_handles_scheduler_restart([actor: :runner], :runner_incarnations)
    end

    test "a scoped wait handles the scheduler disappearing during its final reach lookup" do
      assert {:ok, scope} = GenAgentServer.Scope.new("batch", %{"agents" => ["held"]})
      assert_wait_handles_scheduler_restart([scope: scope], {:scoped_incarnations, scope})
    end

    defp assert_wait_handles_scheduler_restart(opts, request) do
      job = blocked_job("held", runner_access: true)
      wait = Task.async(fn -> GenAgentServer.await_many([job], :all, 5_000, opts) end)
      await_waiter_count(job, 1)

      supervisor = Process.whereis(GenAgentServer)
      manager = Process.whereis(GenAgentServer.Manager)
      jobs = Process.whereis(GenAgentServer.Jobs)
      monitor = Process.monitor(jobs)
      :ok = :sys.suspend(supervisor)

      try do
        :ok = :sys.suspend(manager)

        try do
          assert {:ok, _} = GenAgentServer.cancel(job)
          await_reach_call(manager, wait.pid, request)
          Process.exit(jobs, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^jobs, :killed}, 1_000
        after
          :ok = :sys.resume(manager)
        end

        assert {:error, {:unknown_job, ^job}} = Task.await(wait)
      after
        :ok = :sys.resume(supervisor)
      end
    end
  end

  @tag :tmp_dir
  test "queued turns check the launched working directory and recover in the same session", %{
    path: path,
    tmp_dir: tmp_dir
  } do
    dir = Path.join(tmp_dir, "worktree")
    File.mkdir!(dir)

    boot(path,
      max_concurrent: 1,
      base: %{"backend" => "fake", "options" => %{"working_dir" => tmp_dir}},
      personas: %{"project" => %{"options" => %{"working_dir" => dir, "cwd" => tmp_dir}}}
    )

    assert {:ok, _} = GenAgentServer.start_agent("project", persona: "project")
    assert {:ok, _} = GenAgentServer.start_agent("blocker")
    assert {:ok, first} = GenAgentServer.ask("project", "first", timeout: 1_000)
    assert %{"status" => "completed", "result" => %{"session_id" => sid}} = first
    assert {:ok, %{"cwd_exists" => true}} = GenAgentServer.get_agent("project")

    # Persona edits apply at the next launch. The running agent still uses dir.
    assert {:ok, _} =
             GenAgentServer.put_persona("project", %{"options" => %{"working_dir" => tmp_dir}})

    pid = GenAgent.whereis("blocker")
    :sys.suspend(pid)

    {blocker, queued} =
      try do
        assert {:ok, blocker} = GenAgentServer.submit("blocker", "hold slot")
        assert {:ok, queued} = GenAgentServer.submit("project", "should never reach the backend")
        assert {:ok, %{"status" => "queued"}} = GenAgentServer.get_job(queued)
        File.rmdir!(dir)
        {blocker, queued}
      after
        :sys.resume(pid)
      end

    assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(blocker, 1_000)

    assert {:ok,
            %{
              "status" => "failed",
              "error" => "cwd_missing",
              "error_info" => %{"kind" => "cwd_missing"},
              "result" => nil
            }} = GenAgentServer.await(queued, 1_000)

    assert GenAgentServer.job_error_code(queued) == "cwd_missing"

    assert {:ok, %{"cwd_exists" => false, "session_id" => ^sid}} =
             GenAgentServer.get_agent("project")

    File.mkdir!(dir)
    assert {:ok, recovered} = GenAgentServer.ask("project", "recovered", timeout: 1_000)
    assert %{"status" => "completed", "result" => %{"session_id" => ^sid}} = recovered
    assert text(recovered) =~ "history=1 | first=first"
    assert {:ok, %{"cwd_exists" => true}} = GenAgentServer.get_agent("project")
  end

  @tag :tmp_dir
  test "a missing worktree at startup preserves the saved session", %{path: path, tmp_dir: root} do
    dir = Path.join(root, "removed")
    spec = %{"session_id" => "saved", "options" => %{"working_dir" => dir}}
    boot(path, agents: %{"project" => spec})

    assert [%{"name" => "project", "cwd_exists" => false}] = GenAgentServer.list_agents()
    assert {:ok, %{"error" => "cwd_missing"}} = GenAgentServer.ask("project", "blocked")
    assert {:ok, %{"session_id" => "saved"}} = GenAgentServer.get_agent("project")

    File.mkdir!(dir)
    assert {:ok, %{"result" => %{"session_id" => "saved"}}} = GenAgentServer.ask("project", "ok")
  end

  @tag :tmp_dir
  test "a null working_dir falls back to cwd and an unset directory keeps the backend default",
       %{path: path, tmp_dir: tmp_dir} do
    file = Path.join(tmp_dir, "regular-file")
    File.write!(file, "")

    boot(path, base: %{"backend" => "fake", "options" => %{"working_dir" => tmp_dir}})

    assert {:ok, _} =
             GenAgentServer.start_agent("alias",
               options: %{"working_dir" => nil, "cwd" => file}
             )

    assert {:ok, %{"cwd_exists" => false}} = GenAgentServer.get_agent("alias")

    assert {:ok, %{"status" => "failed", "error" => "cwd_missing"}} =
             GenAgentServer.ask("alias", "blocked", timeout: 1_000)

    assert {:ok, _} = GenAgentServer.start_agent("unset", options: %{"working_dir" => nil})
    assert {:ok, %{"cwd_exists" => nil}} = GenAgentServer.get_agent("unset")

    assert {:ok, %{"status" => "completed"}} =
             GenAgentServer.ask("unset", "allowed", timeout: 1_000)

    assert GenAgentServer.Agent.cwd_exists(<<"bad", 0, "path">>) == false
  end

  describe "personas" do
    test "schema-less and unknown backends redact every option on reads", %{path: path} do
      options = %{"env" => %{"DEMO" => "private"}, "mode" => "private-mode"}
      masked = %{"env" => "[redacted]", "mode" => "[redacted]"}

      boot(path,
        backends: Map.put(@backends, "legacy", GenAgent.Backends.Mock),
        personas: %{
          "legacy" => %{"backend" => "legacy", "options" => options},
          "unknown" => %{"backend" => "unknown", "options" => options}
        }
      )

      assert %{"legacy" => %{"options" => ^masked}, "unknown" => %{"options" => ^masked}} =
               GenAgentServer.list_personas()

      assert {:ok, "a"} = GenAgentServer.start_agent("a", persona: "legacy", options: options)

      assert {:ok, %{"options" => ^masked, "effective_options" => effective}} =
               GenAgentServer.get_agent("a")

      assert effective == Map.put(masked, "persona_tag", "[redacted]")
    end

    test "enum values and internal options come from the backend schema", %{path: path} do
      # No hand-written atom_values or reserved keys.
      boot(path, backends: %{"fake" => %{module: GenAgentServer.FakeBackend}})
      assert {:ok, _} = GenAgentServer.put_persona("p", %{"options" => %{"mode" => "loud"}})

      claude = GenAgentServer.Backends.registry()["claude"]

      assert {:ok, opts} =
               GenAgentServer.Backends.validate(claude, %{
                 "permission_mode" => "accept-edits",
                 "effort" => "high",
                 "model" => "haiku"
               })

      assert opts[:permission_mode] == :accept_edits
      assert opts[:effort] == :high

      for key <- ~w(resume session_id stream_fn continue_session) do
        assert {:error, {:reserved_option, ^key}} =
                 GenAgentServer.Backends.validate(claude, %{key => "x"})
      end

      assert {:error, {:invalid_option, :effort, "extreme"}} =
               GenAgentServer.Backends.validate(claude, %{"effort" => "extreme"})
    end

    test "a custom backend without a schema keeps hand-written atom_values", %{path: path} do
      plain = %{module: GenAgentServer.FakeSchemalessBackend, atom_values: ["mode"]}
      boot(path, backends: %{"plain" => plain})
      spec = GenAgentServer.Backends.registry(%{"plain" => plain})["plain"]
      assert {:ok, [mode: :loud]} = GenAgentServer.Backends.validate(spec, %{"mode" => "loud"})
      assert {:error, :bad_opts} = GenAgentServer.Backends.validate(spec, %{"delay_ms" => 1})
    end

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

      assert {:error, {:persona_in_use, %{"agents" => ["a"], "personas" => []}}} =
               GenAgentServer.delete_persona("p")

      :ok = GenAgentServer.stop_agent("a")
      assert :ok = GenAgentServer.delete_persona("p")
    end
  end

  describe "persona inheritance" do
    defp put!(name, attrs), do: {:ok, _} = GenAgentServer.put_persona(name, attrs)

    test "an agent from a child persona gets the merged chain; null unsets", %{path: path} do
      boot(path)

      put!("root", %{"options" => %{"mode" => "loud", "persona_tag" => "R"}})
      put!("mid", %{"extends" => "root", "options" => %{"mode" => nil}})
      put!("leaf", %{"extends" => "mid", "options" => %{"persona_tag" => "L"}})

      {:ok, _} = GenAgentServer.start_agent("a", persona: "leaf")
      assert {:ok, %{"effective_options" => eff}} = GenAgentServer.get_agent("a")
      assert eff == %{"persona_tag" => "L"}
      assert {:ok, job} = GenAgentServer.ask("a", "hi")
      assert text(job) =~ "[L] hi"

      # An inherited null also unsets a base key.
      put!("bare", %{"options" => %{"persona_tag" => nil}})
      put!("child", %{"extends" => "bare"})
      {:ok, _} = GenAgentServer.start_agent("b", persona: "child")
      assert {:ok, %{"effective_options" => eff}} = GenAgentServer.get_agent("b")
      assert eff == %{}

      # A later level can set an unset key again, and update picks it up.
      put!("again", %{"extends" => "mid", "options" => %{"mode" => "loud"}})

      assert {:ok, %{"effective_options" => %{"mode" => "loud", "persona_tag" => "R"}}} =
               GenAgentServer.update_agent("b", %{"persona" => "again"})
    end

    test "backend and description are inherited unless set", %{path: path} do
      fake = %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}
      boot(path, backends: Map.put(@backends, "fake2", fake))

      put!("root", %{"backend" => "fake2", "description" => "R", "options" => %{}})
      put!("child", %{"extends" => "root"})
      put!("own", %{"extends" => "child", "backend" => "fake", "description" => "O"})

      {:ok, _} = GenAgentServer.start_agent("a", persona: "child")
      {:ok, _} = GenAgentServer.start_agent("b", persona: "own")
      assert {:ok, %{"backend" => "fake2"}} = GenAgentServer.get_agent("a")
      assert {:ok, %{"backend" => "fake"}} = GenAgentServer.get_agent("b")

      personas = GenAgentServer.list_personas()

      assert {:ok, %{"backend" => "fake2", "description" => "R"}} =
               GenAgentServer.Persona.effective(personas, "child")

      assert {:ok, %{"backend" => "fake", "description" => "O"}} =
               GenAgentServer.Persona.effective(personas, "own")
    end

    test "the merged options are validated before saving", %{path: path} do
      plain = %{module: GenAgentServer.FakeSchemalessBackend}
      boot(path, backends: Map.put(@backends, "plain", plain))
      put!("root", %{"options" => %{"delay_ms" => 1}})

      # "plain" has no schema, so its start_session/1 rejects the inherited option.
      assert {:error, :bad_opts} =
               GenAgentServer.put_persona("child", %{"extends" => "root", "backend" => "plain"})

      assert {:error, {:unknown_persona, "child"}} = GenAgentServer.get_persona("child")
    end

    test "unknown parents and cycles are rejected", %{path: path} do
      boot(path)

      assert {:error, {:unknown_persona, "ghost"}} =
               GenAgentServer.put_persona("a", %{"extends" => "ghost"})

      assert {:error, {:persona_cycle, ["a", "a"]}} =
               GenAgentServer.put_persona("a", %{"extends" => "a"})

      put!("a", %{})
      put!("b", %{"extends" => "a"})
      put!("c", %{"extends" => "b"})

      assert {:error, {:persona_cycle, ["a", "c", "b", "a"]}} =
               GenAgentServer.put_persona("a", %{"extends" => "c"})

      assert {:ok, persona} = GenAgentServer.get_persona("a")
      refute Map.has_key?(persona, "extends")
    end

    test "chains are limited to 8, including those of descendants", %{path: path} do
      boot(path)
      put!("p1", %{})
      for i <- 2..8, do: put!("p#{i}", %{"extends" => "p#{i - 1}"})

      assert {:error, {:persona_chain_too_deep, chain}} =
               GenAgentServer.put_persona("p9", %{"extends" => "p8"})

      assert length(chain) == 9

      # Giving the root a parent would push p8 over the limit.
      put!("top", %{})

      assert {:error, {:persona_chain_too_deep, _}} =
               GenAgentServer.put_persona("p1", %{"extends" => "top"})
    end

    test "a persona that others extend cannot be deleted", %{path: path} do
      boot(path)
      put!("root", %{})
      put!("child", %{"extends" => "root"})
      {:ok, _} = GenAgentServer.start_agent("a", persona: "root")

      assert {:error, {:persona_in_use, %{"agents" => ["a"], "personas" => ["child"]}}} =
               GenAgentServer.delete_persona("root")

      :ok = GenAgentServer.stop_agent("a")

      assert {:error, {:persona_in_use, %{"agents" => [], "personas" => ["child"]}}} =
               GenAgentServer.delete_persona("root")

      :ok = GenAgentServer.delete_persona("child")
      assert :ok = GenAgentServer.delete_persona("root")
    end

    test "a parent change that breaks a descendant is rejected", %{path: path} do
      plain = %{module: GenAgentServer.FakeSchemalessBackend}
      boot(path, backends: Map.put(@backends, "strict", plain))
      put!("root", %{})
      put!("mid", %{"extends" => "root"})
      put!("leaf", %{"extends" => "mid", "backend" => "strict"})

      assert {:error, {:invalid_descendant, "leaf", :bad_opts}} =
               GenAgentServer.put_persona("root", %{"options" => %{"delay_ms" => 1}})

      assert {:ok, %{"options" => options}} = GenAgentServer.get_persona("root")
      assert options == %{}

      # A descendant that unsets the key is unaffected by it.
      put!("leaf", %{
        "extends" => "mid",
        "backend" => "strict",
        "options" => %{"delay_ms" => nil}
      })

      put!("root", %{"options" => %{"delay_ms" => 1}})
    end

    test "extends must be a string; nil means no parent", %{path: path} do
      boot(path)

      for bad <- [false, 1, ["root"], %{}] do
        assert {:error, {:invalid_extends, ^bad}} =
                 GenAgentServer.put_persona("p", %{"extends" => bad})
      end

      assert {:error, {:unknown_persona, "p"}} = GenAgentServer.get_persona("p")

      put!("p", %{"extends" => nil})
      assert {:ok, persona} = GenAgentServer.get_persona("p")
      refute Map.has_key?(persona, "extends")
    end

    test "inheritance and inherited nulls survive a file store reload", %{path: path} do
      fake = %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}
      opts = [backends: Map.put(@backends, "fake2", fake)]
      boot(path, opts)

      put!("root", %{"backend" => "fake2", "options" => %{"persona_tag" => nil}})
      put!("child", %{"extends" => "root", "options" => %{"mode" => "loud"}})
      {:ok, _} = GenAgentServer.start_agent("a", persona: "child")
      {:ok, _} = GenAgentServer.ask("a", "remember-me")
      Process.sleep(50)
      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

      boot(path, opts)

      assert {:ok, %{"extends" => "root"}} = GenAgentServer.get_persona("child")

      assert {:ok, %{"backend" => "fake2", "effective_options" => eff, "has_session" => true}} =
               GenAgentServer.get_agent("a")

      assert eff == %{"mode" => "loud"}
      {:ok, job} = GenAgentServer.ask("a", "second")
      assert text(job) =~ "HISTORY=1 | FIRST=REMEMBER-ME"
    end

    test "a broken seeded chain is reported without taking the server down", %{path: path} do
      boot(path, personas: %{"orphan" => %{"extends" => "ghost"}})

      assert {:error, {:unknown_persona, "ghost"}} =
               GenAgentServer.start_agent("a", persona: "orphan")

      assert [] = GenAgentServer.list_agents()
    end
  end

  test "minimal seeded agents can be updated and malformed seeds are reported", %{path: path} do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        boot(path,
          agents: %{
            "seed" => %{"persona" => nil},
            "bad-options" => %{"options" => []},
            "bad-spec" => false,
            "Bad-name\n\e[31mBearer private-log" => %{}
          }
        )

        assert %{"name" => "seed", "state" => "idle"} = List.last(GenAgentServer.list_agents())

        assert {:ok, %{"options" => %{"mode" => "loud"}}} =
                 GenAgentServer.update_agent("seed", %{"options" => %{"mode" => "loud"}})
      end)

    assert log =~ ~s(invalid agent seed "bad-options": options_must_be_an_object)
    assert log =~ ~s(invalid agent seed "bad-spec": agent_spec_must_be_an_object)
    assert log =~ ~s(invalid agent seed "Bad-name Bearer [redacted]": invalid_name)
    refute log =~ "private-log"
  end

  test "quarantine preserves invalid definitions through saves and supports deletion", %{
    path: path
  } do
    bad = %{"backend" => "missing", "options" => %{"env" => %{"EXAMPLE" => "private"}}}
    File.write!(path, JSON.encode!(%{"agents" => %{"persisted" => bad, "broken" => false}}))
    seeds = %{"configured" => %{"options" => []}}
    boot(path, agents: seeds)

    assert Enum.map(GenAgentServer.list_agents(), & &1["status"]) == [
             "invalid",
             "invalid",
             "invalid"
           ]

    assert {:ok, %{"status" => "invalid", "reason" => "unknown_backend"} = invalid} =
             GenAgentServer.get_agent("persisted")

    refute Map.has_key?(invalid, "options")
    assert {:ok, _} = GenAgentServer.put_persona("new", %{})

    assert JSON.decode!(File.read!(path))["agents"] ==
             Map.merge(seeds, %{"persisted" => bad, "broken" => false})

    assert :ok = GenAgentServer.delete_agent("configured")
    assert :ok = GenAgentServer.delete_agent("persisted")
    stop_supervised!(GenAgentServer)
    boot(path, agents: seeds)
    assert [%{"name" => "broken", "status" => "invalid"}] = GenAgentServer.list_agents()
  end

  describe "sessions stay with the backend that issued them" do
    @two_backends Map.put(@backends, "fake2", %{
                    module: GenAgentServer.FakeBackend,
                    atom_values: ["mode"]
                  })

    # An agent on a child persona, holding a session issued by "fake".
    defp agent_with_session(path) do
      boot(path, backends: @two_backends)
      put!("root", %{"backend" => "fake"})
      put!("child", %{"extends" => "root"})
      {:ok, _} = GenAgentServer.start_agent("a", persona: "child")
      {:ok, _} = GenAgentServer.ask("a", "on-fake")
      Process.sleep(50)
      {:ok, %{"session_id" => sid}} = GenAgentServer.get_agent("a")
      assert is_binary(sid)
      sid
    end

    defp assert_fresh_on_fake2 do
      assert {:ok, %{"backend" => "fake2", "session_id" => nil}} = GenAgentServer.get_agent("a")
      {:ok, job} = GenAgentServer.ask("a", "on-fake2")
      assert text(job) =~ "history=0"
    end

    defp reboot(path) do
      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
      boot(path, backends: @two_backends)
    end

    test "on update after an ancestor changes backend", %{path: path} do
      old = agent_with_session(path)
      put!("root", %{"backend" => "fake2"})
      {:ok, _} = GenAgentServer.update_agent("a", %{})
      assert_fresh_on_fake2()

      # A late report from the old backend does not replace the new session.
      Process.sleep(50)
      {:ok, %{"session_id" => new}} = GenAgentServer.get_agent("a")
      send(Process.whereis(GenAgentServer.Manager), {:session, "a", "fake", launch_ref("a"), old})
      _ = GenAgentServer.list_agents()
      assert {:ok, %{"session_id" => ^new}} = GenAgentServer.get_agent("a")
    end

    test "on crash restart", %{path: path} do
      agent_with_session(path)
      put!("root", %{"backend" => "fake2"})
      Process.exit(GenAgent.whereis("a"), :kill)
      Process.sleep(200)
      assert_fresh_on_fake2()
    end

    test "on boot", %{path: path} do
      agent_with_session(path)
      put!("root", %{"backend" => "fake2"})
      reboot(path)
      assert_fresh_on_fake2()
    end

    test "a resume rejected at startup for another reason is surfaced, not masked", %{path: path} do
      agent_with_session(path)
      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

      saved = path |> File.read!() |> JSON.decode!()
      saved = put_in(saved, ["agents", "a", "session_id"], "lost-123")
      File.write!(path, JSON.encode!(saved))

      ExUnit.CaptureLog.capture_log(fn -> boot(path, backends: @two_backends) end)

      assert {:ok, %{"status" => "invalid", "reason" => "session_not_found"}} =
               GenAgentServer.get_agent("a")

      # The definition keeps its session id for the operator to repair.
      assert saved_session(path, "a") == "lost-123"
    end

    for bad <- ["", 123, ["x"]] do
      test "an invalid stored session id #{inspect(bad)} is cleared and persisted", %{path: path} do
        bad = unquote(Macro.escape(bad))
        agents = %{"a" => %{"session_id" => bad}}

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            boot(path, agents: agents)

            assert {:ok, %{"state" => "idle", "has_session" => false}} =
                     GenAgentServer.get_agent("a")
          end)

        assert log =~ "invalid stored session id"
        assert saved_session(path, "a") == nil
      end
    end

    test "a session the backend no longer has fails the job with its message", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, job} = GenAgentServer.ask("a", "cli-exit", timeout: 2_000)
      assert job["status"] == "failed"
      assert job["error"] =~ "no rollout found for thread id t-1"
      # Raw CLI messages are not classified; only core's session_not_found is.
      refute GenAgentServer.Backends.resume_target_missing?({:cli_exit, "no rollout found"})

      # An explicit reset still drops the stored session.
      assert {:ok, %{"has_session" => false}} =
               GenAgentServer.update_agent("a", %{"reset_session" => true})
    end

    test "session_not_found fails the job, clears the persisted id and the next turn works",
         %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      assert ok["status"] == "completed"
      sid = ok["result"]["session_id"]
      assert {:ok, %{"session_id" => ^sid}} = GenAgentServer.get_agent("a")
      assert saved_session(path, "a") == sid

      {:ok, job} = GenAgentServer.ask("a", "session-missing", timeout: 2_000)
      assert job["status"] == "failed"
      assert job["error"] =~ "stored session no longer exists"
      assert job["error"] =~ "next turn starts a fresh session"
      refute job["error"] =~ sid

      # The dead id is dropped immediately, not on the next successful turn.
      _ = GenAgentServer.list_agents()
      assert saved_session(path, "a") == nil
      assert {:ok, %{"has_session" => false}} = GenAgentServer.get_agent("a")

      # The failed prompt is not resubmitted; the next turn starts fresh.
      {:ok, next} = GenAgentServer.ask("a", "again", timeout: 2_000)
      assert next["status"] == "completed"
      assert next["result"]["text"] =~ "history=0"
    end

    test "resume_target_missing?/1 recognizes core's error and the plain tuple" do
      alias GenAgentServer.Backends
      err = GenAgent.Backend.Error.new(:claude, :session_not_found, %{session_id: "s-1"})
      assert Backends.resume_target_missing?(err)
      assert Backends.missing_session_id(err) == "s-1"
      # The legacy tuple counts only at startup, for the id being resumed.
      refute Backends.resume_target_missing?({:session_not_found, "s-2"})
      assert Backends.resume_target_missing?({:session_not_found, "s-2"}, "s-2")
      refute Backends.resume_target_missing?({:session_not_found, "s-2"}, "other")
      refute Backends.resume_target_missing?({:session_not_found, ""}, "")
      refute Backends.resume_target_missing?(:session_not_found)
      # A normalized error without a usable id names nothing to clear.
      assert Backends.missing_session_id(
               GenAgent.Backend.Error.new(:claude, :session_not_found, %{})
             ) ==
               nil

      assert Backends.missing_session_id(
               GenAgent.Backend.Error.new(:claude, :session_not_found, %{session_id: ""})
             ) == nil

      refute Backends.resume_target_missing?(GenAgent.Backend.Error.new(:claude, :other, %{}))
    end

    test "a legacy tuple at turn time is an ordinary job error and keeps the stored id",
         %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      sid = ok["result"]["session_id"]
      Process.sleep(50)

      {:ok, job} = GenAgentServer.ask("a", "legacy-missing", timeout: 2_000)
      assert job["status"] == "failed"
      refute job["error"] =~ "stored session no longer exists"
      _ = GenAgentServer.list_agents()
      assert saved_session(path, "a") == sid
    end

    test "a missing-session report without an id never clears", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      sid = ok["result"]["session_id"]
      Process.sleep(50)
      manager = Process.whereis(GenAgentServer.Manager)

      for bad <- [nil, ""] do
        send(manager, {:session_missing, "a", "fake", launch_ref("a"), bad})
      end

      _ = GenAgentServer.list_agents()
      assert saved_session(path, "a") == sid
    end

    test "an update processed before the old agent's session reports does not resume a dead id",
         %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      sid = ok["result"]["session_id"]
      assert {:ok, %{"session_id" => ^sid}} = GenAgentServer.get_agent("a")
      assert saved_session(path, "a") == sid
      manager = Process.whereis(GenAgentServer.Manager)

      # The update is queued first; the old agent then fails with the missing
      # session, so its reports arrive behind the update in the mailbox.
      :sys.suspend(manager)

      update =
        Task.async(fn ->
          GenAgentServer.update_agent("a", %{"options" => %{"persona_tag" => "x"}})
        end)

      Process.sleep(100)
      {:ok, job} = GenAgentServer.ask("a", "session-missing", timeout: 2_000)
      assert job["status"] == "failed"
      :sys.resume(manager)

      assert {:ok, %{"has_session" => false, "session_id" => nil}} = Task.await(update, 5_000)
      assert saved_session(path, "a") == nil

      {:ok, next} = GenAgentServer.ask("a", "again", timeout: 2_000)
      assert next["status"] == "completed"
      assert next["result"]["text"] =~ "history=0"
    end

    # Queue `changes` ahead of the old agent's missing-session report, so the
    # update's drains are what see it. `flip` runs once the job has failed,
    # just before the manager gets to work.
    defp update_behind_missing_session(path, start_opts, changes, flip \\ fn -> :ok end) do
      boot(path,
        backends: Map.put(@backends, "probe", %{module: GenAgentServer.FakeProbeBackend}),
        base: %{"backend" => "fake", "options" => %{}}
      )

      {:ok, _} = GenAgentServer.start_agent("a", start_opts)
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      sid = ok["result"]["session_id"]
      # The manager finishes its synchronous save before answering this read.
      assert {:ok, %{"session_id" => ^sid}} = GenAgentServer.get_agent("a")
      assert saved_session(path, "a") == sid

      manager = Process.whereis(GenAgentServer.Manager)
      :sys.suspend(manager)
      update = Task.async(fn -> GenAgentServer.update_agent("a", changes) end)
      Process.sleep(100)
      {:ok, job} = GenAgentServer.ask("a", "session-missing", timeout: 2_000)
      assert job["status"] == "failed"
      flip.()
      :sys.resume(manager)
      Task.await(update, 5_000)
    end

    test "a confirmed clear is saved when the update is rejected by validation", %{path: path} do
      assert {:error, _} =
               update_behind_missing_session(path, [], %{"options" => %{"no_such_option" => 1}})

      assert saved_session(path, "a") == nil
    end

    test "a confirmed clear is saved when the replacement fails and the rollback works",
         %{path: path} do
      :persistent_term.erase({GenAgentServer.FakeProbeBackend, :calls, "k-b"})

      # Fails at launch (after passing validation), not in validation.
      assert {:error, {:unknown_agent, "k-b"}} =
               update_behind_missing_session(path, [], %{
                 "backend" => "probe",
                 "options" => %{"env" => %{"FAIL_AT_START" => "k-b"}}
               })

      assert saved_session(path, "a") == nil
      assert {:ok, %{"backend" => "fake", "has_session" => false}} = GenAgentServer.get_agent("a")
    end

    test "a confirmed clear is saved when the replacement and the rollback both fail",
         %{path: path} do
      :persistent_term.erase({GenAgentServer.FakeProbeBackend, :calls, "k-c2"})
      key = {GenAgentServer.FakeProbeBackend, :fail_when, "k-c"}
      :persistent_term.put(key, false)
      on_exit(fn -> :persistent_term.erase(key) end)

      assert {:error, {:unknown_agent, "k-c2"}} =
               update_behind_missing_session(
                 path,
                 [backend: "probe", options: %{"env" => %{"FAIL_WHEN" => "k-c"}}],
                 %{"options" => %{"env" => %{"FAIL_AT_START" => "k-c2"}}},
                 fn -> :persistent_term.put(key, true) end
               )

      assert saved_session(path, "a") == nil
    end

    test "a malformed normalized error payload never raises in the error callback" do
      for raw <- [%URI{}, %{session_id: 5}, %{"session_id" => ""}, "text", nil] do
        err = GenAgent.Backend.Error.new(:claude, :session_not_found, raw)
        assert GenAgentServer.Backends.missing_session_id(err) == nil

        assert {:noreply, %{}} =
                 GenAgentServer.Agent.handle_error(make_ref(), err, %{
                   agent: "a",
                   manager: self(),
                   backend: "fake",
                   launch: "l",
                   turns: 0
                 })

        refute_received {:session_missing, _, _, _, _}
      end
    end

    test "a missing-session report for a stale launch or newer id is ignored", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, ok} = GenAgentServer.ask("a", "hello", timeout: 2_000)
      sid = ok["result"]["session_id"]
      Process.sleep(50)
      manager = Process.whereis(GenAgentServer.Manager)

      send(manager, {:session_missing, "a", "fake", "stale-launch", sid})
      send(manager, {:session_missing, "a", "fake", launch_ref("a"), "some-older-id"})
      _ = GenAgentServer.list_agents()
      assert saved_session(path, "a") == sid
    end

    test "a backend without resume support starts fresh with a warning", %{path: path} do
      backends =
        Map.put(@backends, "noresume", %{
          module: GenAgentServer.FakeNoResumeBackend,
          atom_values: ["mode"]
        })

      agents = %{"a" => %{"backend" => "noresume", "session_id" => "sess-old"}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          boot(path, backends: backends, agents: agents)

          # The rejected id is cleared and persisted before any new session exists.
          assert {:ok, %{"has_session" => false}} = GenAgentServer.get_agent("a")
          assert saved_session(path, "a") == nil

          {:ok, job} = GenAgentServer.ask("a", "hello")
          assert text(job) =~ "history=0"
        end)

      assert log =~ "could not resume session"
    end

    test "a late report from a superseded launch cannot undo a reset", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a", options: %{"watchdog_ms" => 5_000})
      old_launch = launch_ref("a")

      # A turn is running and has already reported its session id.
      task = Task.async(fn -> GenAgentServer.ask("a", "session-slow:3000", timeout: 10_000) end)
      Process.sleep(200)
      assert sid = session_of("a")

      assert {:ok, %{"has_session" => false}} =
               GenAgentServer.update_agent("a", %{"reset_session" => true, "force" => true})

      refute launch_ref("a") == old_launch

      # The old task's report was already queued behind the reset.
      send(
        Process.whereis(GenAgentServer.Manager),
        {:session, "a", "fake", old_launch, sid}
      )

      send(
        Process.whereis(GenAgentServer.Manager),
        {:session, "a", "fake", old_launch, "late-other"}
      )

      assert {:ok, %{"has_session" => false}} = GenAgentServer.get_agent("a")
      assert session_of("a") == nil
      assert saved_session(path, "a") == nil
      Task.shutdown(task, :brutal_kill)

      # The new launch's own reports are accepted.
      {:ok, _} = GenAgentServer.ask("a", "after-reset")
      Process.sleep(50)
      assert session_of("a")
    end

    test "stop and recreate ignores reports from the earlier agent", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      old_launch = launch_ref("a")
      :ok = GenAgentServer.stop_agent("a")
      {:ok, _} = GenAgentServer.start_agent("a")

      send(Process.whereis(GenAgentServer.Manager), {:session, "a", "fake", old_launch, "old"})
      assert session_of("a") == nil
    end

    test "dropped internal options and quarantine repair", %{path: path} do
      File.write!(
        path,
        JSON.encode!(%{
          "personas" => %{"p" => %{"options" => %{"legacy_flag" => false, "persona_tag" => "P"}}},
          "agents" => %{
            "legacy" => %{"persona" => "p", "options" => %{"legacy_flag" => false}},
            "broken" => %{"options" => %{"frob" => 1}}
          }
        })
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          boot(path)
          GenAgentServer.list_agents()
        end)

      assert log =~ ~s(dropped internal option "legacy_flag" from "agent legacy")
      assert log =~ ~s(dropped internal option "legacy_flag" from "persona p")

      assert {:ok, %{"state" => "idle"}} = GenAgentServer.get_agent("legacy")
      assert {:ok, %{"status" => "invalid"}} = GenAgentServer.get_agent("broken")

      saved = path |> File.read!() |> JSON.decode!()
      assert saved["agents"]["legacy"]["options"] == %{}
      assert saved["personas"]["p"]["options"] == %{"persona_tag" => "P"}

      # A repair that is still invalid leaves it quarantined.
      assert {:error, {:unknown_option, "frob"}} =
               GenAgentServer.update_agent("broken", %{"options" => %{"other" => 1}})

      assert {:ok, %{"status" => "invalid"}} = GenAgentServer.get_agent("broken")

      # A valid repair reactivates it.
      assert {:ok, %{"name" => "broken"}} =
               GenAgentServer.update_agent("broken", %{
                 "replace_options" => true,
                 "options" => %{"persona_tag" => "fixed"}
               })

      assert {:ok, %{"state" => state}} = GenAgentServer.get_agent("broken")
      assert state in ["idle", "running"]
      {:ok, job} = GenAgentServer.ask("broken", "hi")
      assert text(job) =~ "[fixed]"

      saved = path |> File.read!() |> JSON.decode!()
      assert saved["agents"]["broken"]["options"] == %{"persona_tag" => "fixed"}
    end

    test "state saved without the issuing backend still resumes", %{path: path} do
      sid = agent_with_session(path)
      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

      saved = path |> File.read!() |> JSON.decode!()
      assert saved["agents"]["a"]["session_backend"] == "fake"
      {_, saved} = pop_in(saved, ["agents", "a", "session_backend"])
      File.write!(path, JSON.encode!(saved))

      boot(path, backends: @two_backends)

      assert {:ok, %{"session_id" => ^sid}} = GenAgentServer.get_agent("a")
      {:ok, job} = GenAgentServer.ask("a", "again")
      assert text(job) =~ "first=on-fake"
      saved = path |> File.read!() |> JSON.decode!()
      assert saved["agents"]["a"]["session_backend"] == "fake"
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

    test "an await timeout removes the last waiter for a running job", %{path: path} do
      boot(path)
      Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
      assert {:ok, _} = GenAgentServer.start_agent("a")
      assert {:ok, job} = GenAgentServer.submit("a", "block:wait")
      assert_receive {:backend_turn_started, "wait", _}, 1_000

      assert {:ok, %{"status" => "running"}} = GenAgentServer.await(job, 0)
      refute waiter_pending?(job)
    end

    test "an exited caller releases only its own waiter while the job keeps running", %{
      path: path
    } do
      boot(path)
      Process.register(self(), GenAgentServer.FakeBackend.TurnObserver)
      assert {:ok, _} = GenAgentServer.start_agent("a")
      assert {:ok, job} = GenAgentServer.submit("a", "block:wait")
      assert_receive {:backend_turn_started, "wait", _}, 1_000

      {caller, monitor} = spawn_monitor(fn -> GenAgentServer.await(job, 60_000) end)
      remaining = Task.async(fn -> GenAgentServer.await(job, 60_000) end)
      await_waiter_count(job, 2)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}, 1_000

      await_waiter_count(job, 1)
      assert {:ok, %{"status" => "running"}} = GenAgentServer.get_job(job)

      assert {:ok, _} = GenAgentServer.cancel(job)
      assert {:ok, %{"status" => "interrupted"}} = Task.await(remaining)
      refute waiter_pending?(job)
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

    test "a completed job with zero retention expires on the first sweep", %{path: path} do
      boot(path, job_ttl_ms: 0)
      {:ok, _} = GenAgentServer.start_agent("a")
      assert {:ok, %{"id" => id, "status" => "completed"}} = GenAgentServer.ask("a", "hi")
      jobs = Process.whereis(GenAgentServer.Jobs)
      # Simulate a wall clock ahead of the VM clock at the job's finish time.
      finished_ms = System.system_time(:millisecond) + 86_400_000
      finished_at = finished_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

      :sys.replace_state(jobs, fn state ->
        assert state.expiry_clock == (&System.os_time/1)
        [{^id, job, private}] = :ets.lookup(state.table, id)
        :ets.insert(state.table, {id, %{job | "finished_at" => finished_at}, private})
        %{state | expiry_clock: fn :millisecond -> finished_ms end}
      end)

      send(jobs, :sweep)
      GenAgentServer.capacity()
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

    test "provider errors expose bounded fields without raw details", %{path: path} do
      boot(path)
      assert {:ok, _} = GenAgentServer.start_agent("a")

      assert {:ok, %{"status" => "failed", "error" => error, "error_info" => info}} =
               GenAgentServer.ask("a", "provider-error")

      assert error == String.duplicate("x", 256)

      assert info == %{
               "provider" => "claude",
               "kind" => "authentication",
               "retryable" => false,
               "status" => 401
             }
    end

    test "job and cancellation errors retain readable details", %{path: path} do
      boot(path)
      assert {:ok, "a"} = GenAgentServer.start_agent("a")

      assert {:ok, %{"error" => "CLI exited unexpectedly", "error_info" => nil}} =
               GenAgentServer.ask("a", "binary-error")

      assert {:ok, id} = GenAgentServer.submit("a", "slow:2000")
      jobs = Process.whereis(GenAgentServer.Jobs)
      [{^id, _, %{ref: ref}}] = :ets.lookup(GenAgentServer.Jobs.table(GenAgentServer.Jobs), id)

      tag = make_ref()
      from = {self(), tag}
      :sys.replace_state(jobs, fn state -> put_in(state.cancelling[id], [from]) end)
      send(jobs, {:cancel_result, id, ref, from, {:interrupt, {:error, :not_found}}})
      assert_receive {^tag, {:ok, %{"cancel_result" => "interrupt: error: not_found"}}}

      send(jobs, {:gen_agent, :admission, "a", ref, {:error, :queue_full}})
      assert {:ok, %{"error" => "rejected: queue_full"}} = GenAgentServer.await(id, 1000)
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

      assert error =~ "RuntimeError"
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
                  "cached_input_tokens" => 3,
                  "cache_write_input_tokens" => 4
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
               "cached_input_tokens" => 3,
               "cache_write_input_tokens" => 4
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

  describe "runner options" do
    test "watchdog_ms bounds a turn and is not passed to the backend", %{path: path} do
      boot(path)

      assert {:error, {:invalid_option, "watchdog_ms", "soon"}} =
               GenAgentServer.start_agent("bad", options: %{"watchdog_ms" => "soon"})

      {:ok, _} = GenAgentServer.start_agent("a", options: %{"watchdog_ms" => 100})
      {:ok, job} = GenAgentServer.ask("a", "slow:500", timeout: 2_000)
      assert job["status"] == "failed" and job["error"] =~ "timeout"
      {:ok, ok} = GenAgentServer.ask("a", "quick", timeout: 2_000)
      assert ok["status"] == "completed"
    end
  end

  describe "early session ids" do
    defp launch_ref(name), do: :sys.get_state(GenAgentServer.Manager).launches[name]

    defp session_of(name), do: elem(GenAgentServer.get_agent(name), 1)["session_id"]

    defp saved_session(path, name),
      do: path |> File.read!() |> JSON.decode!() |> get_in(["agents", name, "session_id"])

    test "a failed first turn still persists the session id", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      assert session_of("a") == nil

      {:ok, job} = GenAgentServer.ask("a", "session-fail", timeout: 2_000)
      assert job["status"] == "failed"
      Process.sleep(50)

      assert sid = session_of("a")
      assert saved_session(path, "a") == sid
    end

    test "a watchdog kill mid-turn keeps the conversation across a restart", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a", options: %{"watchdog_ms" => 150})

      {:ok, job} = GenAgentServer.ask("a", "session-slow:1000", timeout: 3_000)
      assert job["status"] == "failed" and job["error"] =~ "timeout"
      Process.sleep(50)
      assert sid = saved_session(path, "a")

      stop_supervised!(GenAgentServer)
      for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
      boot(path)

      assert session_of("a") == sid
      {:ok, job} = GenAgentServer.ask("a", "again")
      assert text(job) =~ "history=1" and text(job) =~ "first=session-slow:1000"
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

    test "a job queued before a backend switch runs on, and is limited by, the new backend",
         %{path: path} do
      backends =
        Map.put(@backends, "fake2", %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]})

      boot(path, backends: backends, max_concurrent_per_backend: %{"fake" => 1})
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, blocker} = GenAgentServer.run("slow:400")
      Process.sleep(20)
      {:ok, first} = GenAgentServer.submit("a", "one")
      {:ok, second} = GenAgentServer.submit("a", "two")
      assert {:ok, %{"status" => "queued"}} = GenAgentServer.get_job(first)
      {:ok, _} = GenAgentServer.update_agent("a", %{"backend" => "fake2"})

      # Neither waits for the busy "fake" slot, and order is kept.
      assert {:ok, %{"status" => "completed", "backend" => "fake2"} = j1} =
               GenAgentServer.await(first, 300)

      assert {:ok, %{"status" => "completed"} = j2} = GenAgentServer.await(second, 300)
      assert j1["started_at"] <= j2["started_at"]
      assert {:ok, %{"status" => "running"}} = GenAgentServer.get_job(blocker)
    end

    test "queued jobs never reach a new agent created under the same name", %{path: path} do
      boot(path, max_concurrent: 1)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.start_agent("b")
      {:ok, _blocker} = GenAgentServer.submit("b", "slow:200")
      {:ok, stale} = GenAgentServer.submit("a", "stale-prompt")
      :ok = GenAgentServer.stop_agent("a")
      {:ok, _} = GenAgentServer.start_agent("a")

      assert {:ok, %{"status" => "failed", "error" => error}} = GenAgentServer.await(stale, 1_000)
      assert error =~ "agent_gone"
      {:ok, job} = GenAgentServer.ask("a", "fresh", timeout: 5_000)
      refute text(job) =~ "stale-prompt"
    end

    test "dispatch and settlement do not wait on a blocked manager", %{path: path} do
      boot(path, max_concurrent: 4)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, first} = GenAgentServer.submit("a", "slow:100")
      manager = Process.whereis(GenAgentServer.Manager)
      :sys.suspend(manager)

      try do
        {:ok, second} = GenAgentServer.submit("a", "two")
        assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(first, 2_000)
        assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(second, 2_000)
      after
        :sys.resume(manager)
      end
    end

    test "jobs queued behind a crash wait for the restarted agent", %{path: path} do
      boot(path, max_concurrent: 10)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, running} = GenAgentServer.submit("a", "slow:300")
      {:ok, queued} = GenAgentServer.submit("a", "after-crash")
      Process.sleep(30)
      Process.exit(GenAgent.whereis("a"), :kill)

      assert {:ok, %{"status" => "failed"}} = GenAgentServer.await(running, 2_000)

      assert {:ok, %{"status" => "completed", "result" => %{"text" => t}}} =
               GenAgentServer.await(queued, 2_000)

      assert t =~ "after-crash"
    end

    test "the queue is bounded and prompts are dropped once dispatched", %{path: path} do
      boot(path, max_concurrent: 1, max_pending: 2)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, running} = GenAgentServer.submit("a", "slow:200")
      {:ok, _} = GenAgentServer.submit("a", "q1")
      {:ok, _} = GenAgentServer.submit("a", "q2")
      assert {:error, {:queue_full, 2}} = GenAgentServer.submit("a", "q3")

      table = GenAgentServer.Jobs.table(GenAgentServer.Jobs)
      assert [{_, _, %{prompt: nil}}] = :ets.lookup(table, running)
    end

    test "settling an old run never stops a new agent that reused its name", %{path: path} do
      boot(path, max_concurrent: 1)
      {:ok, _} = GenAgentServer.start_agent("b")
      {:ok, _blocker} = GenAgentServer.submit("b", "slow:200")
      {:ok, run} = GenAgentServer.run("hi")
      {:ok, %{"agent" => name}} = GenAgentServer.get_job(run)
      :ok = GenAgentServer.stop_agent(name)
      {:ok, _} = GenAgentServer.start_agent(name)

      assert {:ok, %{"status" => "failed"}} = GenAgentServer.await(run, 1_000)
      Process.sleep(100)
      assert {:ok, %{"ephemeral" => false}} = GenAgentServer.get_agent(name)
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask(name, "still here")
    end

    test "a stale manager push does not override a newer target", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.ask("a", "warm")
      jobs = Process.whereis(GenAgentServer.Jobs)
      send(jobs, {:agent_removed, "a", 0})

      send(
        jobs,
        {:agent_target, "a",
         %{pid: nil, backend: "fake", persona: nil, ephemeral: false, incarnation: "old", seq: 0}}
      )

      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "after", timeout: 2_000)
    end

    test "queued jobs fail when their agent exits normally", %{path: path} do
      boot(path, max_concurrent: 1)
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, _} = GenAgentServer.start_agent("b")
      {:ok, _blocker} = GenAgentServer.submit("b", "slow:200")
      {:ok, queued} = GenAgentServer.submit("a", "never")
      GenAgent.stop("a", GenAgentServer.Agents)

      assert {:ok, %{"status" => "failed", "error" => e}} = GenAgentServer.await(queued, 1_000)
      assert e =~ "agent_not_running"
    end

    test "a restarted Jobs disposes of orphaned run agents", %{path: path} do
      boot(path, max_ephemeral: 1, max_concurrent: 1)
      {:ok, _} = GenAgentServer.start_agent("b")
      {:ok, _} = GenAgentServer.submit("b", "slow:300")
      {:ok, _orphaned} = GenAgentServer.run("hi")
      jobs = Process.whereis(GenAgentServer.Jobs)
      Process.exit(jobs, :kill)
      # orphans are disposed of after a grace period
      Process.sleep(2_300)
      assert Process.whereis(GenAgentServer.Jobs) not in [nil, jobs]
      assert {:ok, id} = GenAgentServer.run("again")
      assert {:ok, %{"status" => "completed"}} = GenAgentServer.await(id, 2_000)
    end

    test "a lookup made before the name was recreated is refused", %{path: path} do
      boot(path)
      {:ok, _} = GenAgentServer.start_agent("a")
      manager = Process.whereis(GenAgentServer.Manager)
      jobs = Process.whereis(GenAgentServer.Jobs)
      old = GenServer.call(manager, {:job_target, "a"})
      :ok = GenAgentServer.stop_agent("a")

      # Stale lookup with a dead pid, after the removal record has expired.
      :sys.replace_state(jobs, &%{&1 | tombstones: %{}})

      assert {:error, {:unknown_agent, "a"}} =
               GenServer.call(jobs, {:submit, "a", "p", %{target: old}})

      # Stale lookup while a new agent holds the name.
      {:ok, _} = GenAgentServer.start_agent("a")

      assert {:error, {:unknown_agent, "a"}} =
               GenServer.call(jobs, {:submit, "a", "p", %{target: old}})

      assert {:ok, %{"status" => "completed"}} = GenAgentServer.ask("a", "fresh", timeout: 2_000)
    end

    test "submitting to an unknown agent while the manager is stuck returns an error",
         %{path: path} do
      boot(path)
      manager = Process.whereis(GenAgentServer.Manager)
      :sys.suspend(manager)

      try do
        assert {:error, :manager_unavailable} = GenAgentServer.submit("ghost", "hi")
        assert %{"running" => 0} = GenAgentServer.capacity()
      after
        :sys.resume(manager)
      end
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
      assert err == "agent_down: killed"
      # A dispatched turn counts even if the agent dies before streaming anything.
      assert %{"jobs" => %{"failed" => 1}, "turns" => 1} = GenAgentServer.usage()["total"]
    end
  end

  describe "agent environment scrubbing" do
    test "server credentials and configured names are unset in the agent env", %{path: path} do
      boot(path, scrub_env: ["MY_SECRET"])
      {:ok, _} = GenAgentServer.start_agent("a")
      {:ok, job} = GenAgentServer.ask("a", "env")

      for name <- ["GEN_AGENT_SERVER_TOKEN", "GEN_AGENT_SERVER_TOKEN_FILE", "MY_SECRET"],
          do: assert(text(job) =~ ~s("#{name}" => false))
    end

    test "explicit persona and agent env still applies", %{path: path} do
      boot(path,
        scrub_env: ["MY_SECRET"],
        personas: %{"p" => %{"options" => %{"env" => %{"MY_SECRET" => "kept"}}}},
        agents: %{}
      )

      {:ok, _} = GenAgentServer.start_agent("a", persona: "p")
      {:ok, job} = GenAgentServer.ask("a", "env")
      assert text(job) =~ ~s("MY_SECRET" => "kept")
      assert text(job) =~ ~s("GEN_AGENT_SERVER_TOKEN" => false)

      {:ok, _} =
        GenAgentServer.start_agent("b",
          options: %{"env" => %{"GEN_AGENT_SERVER_TOKEN" => "explicit"}}
        )

      {:ok, job} = GenAgentServer.ask("b", "env")
      assert text(job) =~ ~s("GEN_AGENT_SERVER_TOKEN" => "explicit")
      assert text(job) =~ ~s("GEN_AGENT_SERVER_TOKEN_FILE" => false)

      # The scrub is not stored: reads show only what was configured.
      assert {:ok, %{"effective_options" => %{"env" => "[redacted]"}}} =
               GenAgentServer.get_agent("a")
    end

    test "the scrub is in place before the validation probe can spawn", %{path: path} do
      Application.put_env(:gen_agent_server, :probe_pid, self())
      on_exit(fn -> Application.delete_env(:gen_agent_server, :probe_pid) end)

      boot(path,
        scrub_env: ["MY_SECRET"],
        backends: %{"probe" => %{module: GenAgentServer.FakeProbeBackend}},
        base: %{"backend" => "probe"}
      )

      # Every start_session/1 call, including the validation probe, sees it.
      assert {:ok, _} = GenAgentServer.put_persona("p", %{"options" => %{}})
      assert_receive {:probe_env, env}
      assert env["GEN_AGENT_SERVER_TOKEN"] == false
      assert env["MY_SECRET"] == false

      {:ok, _} = GenAgentServer.start_agent("a", persona: "p")
      assert_receive {:probe_env, %{"GEN_AGENT_SERVER_TOKEN_FILE" => false}}
      flush_probes()

      assert {:ok, _} =
               GenAgentServer.run("hi", persona: "p") |> then(&GenAgentServer.await(elem(&1, 1)))

      assert_receive {:probe_env, %{"MY_SECRET" => false}}
    end

    defp flush_probes do
      receive do
        {:probe_env, _} -> flush_probes()
      after
        50 -> :ok
      end
    end

    test "a backend without an env option warns that agents inherit the environment", %{
      path: path
    } do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          boot(path, backends: %{"plain" => %{module: GenAgentServer.FakeSchemalessBackend}})
        end)

      assert log =~ ~s(backend "plain" has no env option)
      assert log =~ "inherit the server environment"
      refute log =~ ~s(backend "fake")
    end

    test "backends without an env option are left alone" do
      spec = GenAgentServer.Backends.registry(%{"s" => GenAgentServer.FakeSchemalessBackend})["s"]
      assert GenAgentServer.Backends.scrub_env(spec, a: 1) == [a: 1]
    end

    test "the merge does not crash on entry types the backend accepts" do
      spec = GenAgentServer.Backends.registry()["codex"]

      if spec do
        # Charlist names and values (as Codex's env option allows), an atom
        # name and a charlist overriding a scrubbed name.
        env = [{~c"A", ~c"b"}, {:B, "c"}, {~c"GEN_AGENT_SERVER_TOKEN", ~c"explicit"}]
        opts = GenAgentServer.Backends.scrub_env(spec, [env: env], ["X"])

        assert opts[:env]["A"] == ~c"b"
        assert opts[:env]["B"] == "c"
        assert opts[:env]["GEN_AGENT_SERVER_TOKEN"] == ~c"explicit"
        assert opts[:env]["GEN_AGENT_SERVER_RUNNER_TOKEN"] == false
        assert opts[:env]["X"] == false
        assert :ok = GenAgent.Backend.validate_options(spec.module, opts)
      end
    end

    test "CLI adapters accept the scrubbed env" do
      for name <- ["claude", "codex"],
          spec = GenAgentServer.Backends.registry()[name],
          spec != nil do
        opts = GenAgentServer.Backends.scrub_env(spec, [], ["X"])
        assert opts[:env]["GEN_AGENT_SERVER_TOKEN"] == false
        assert :ok = GenAgent.Backend.validate_options(spec.module, opts)
      end
    end
  end
end
