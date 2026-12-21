defmodule GenAgentServer.TasksCase do
  # One suite, run against both stores.
  defmacro __using__(store: store) do
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      use ExUnit.Case, async: false

      alias GenAgentServer, as: Server

      @store unquote(store)
      @moduletag :tmp_dir

      setup %{tmp_dir: dir} do
        for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

        store =
          case @store do
            :memory -> {Server.TaskStore.Memory, []}
            :sqlite -> {Server.TaskStore.SQLite, path: Path.join(dir, "tasks.db")}
          end

        opts = [
          backends: %{
            "fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]},
            "live" => %{module: GenAgentServer.FakeLiveBackend, atom_values: ["mode"]}
          },
          base: %{"backend" => "fake", "options" => %{}},
          personas: %{"worker" => %{"options" => %{}}, "talker" => %{"backend" => "live"}},
          task_store: store
        ]

        start_supervised!({Server, opts})

        {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

        {:ok, runner} =
          Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

        {:ok, admin: admin, runner: runner, opts: opts}
      end

      defp start!(prompt, opts \\ []) do
        {:ok, task} =
          Server.task_start("A title", prompt, Keyword.put_new(opts, :persona, "worker"))

        task
      end

      defp get!(id) do
        {:ok, task} = Server.task_get(id)
        task
      end

      # Jobs tells the task process before it answers waiters.
      defp finish!(task) do
        {:ok, _} = Server.await(task["job_id"], 5_000)
        get!(task["id"])
      end

      defp canonical(%{} = map),
        do: map |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

      defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
      defp canonical(value), do: value

      defp scoped(scope) do
        auth = %{role: :runner, subject: "principal:" <> scope.name, scope: scope}
        {:ok, client} = Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: auth)
        on_exit(fn -> Snodo.Client.close(client) end)
        client
      end

      # The key the worker reads in its first prompt (the fake agent echoes it).
      defp key(task) do
        {:ok, job} = Server.await(task["job_id"], 5_000)
        [_, key] = Regex.run(~r/report_key "([^"]+)"/, job["result"]["text"])
        key
      end

      # Waits until `pid` (suspended) holds `n` messages.
      defp wait_queued(pid, n, tries \\ 400)
      defp wait_queued(_pid, n, 0), do: flunk("#{n} messages never queued")

      defp wait_queued(pid, n, tries) do
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, len} when len >= n ->
            :ok

          _ ->
            Process.sleep(5)
            wait_queued(pid, n, tries - 1)
        end
      end

      defp collect_trace(pid, acc) do
        receive do
          {:trace, ^pid, :receive, msg} -> collect_trace(pid, [msg | acc])
        after
          100 -> acc
        end
      end

      # As a task started before report keys.
      defp strip_key!(id) do
        :sys.replace_state(GenAgentServer.Tasks, fn t ->
          {:ok, stored} = t.mod.get(t.ref, id)
          :ok = t.mod.commit(t.ref, Map.drop(stored, ["report_key", "report_key_hash"]), [])
          t
        end)
      end

      defp kinds(task), do: Enum.map(task["events"], & &1["kind"])

      defp call(client, tool, args) do
        {:ok, r} = Snodo.Client.call_tool(client, tool, args, timeout: 30_000)
        {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
      end

      describe "task_start" do
        test "records the task and runs the prompt on its own agent" do
          task =
            start!("do it",
              owner: "me",
              tags: ["b", "a", "a"],
              priority: :important,
              provider: "claude",
              role: "review"
            )

          assert "task_" <> short = task["id"]
          assert task["agent"] == "task-" <> short

          assert %{
                   "state" => "working",
                   "title" => "A title",
                   "owner" => "me",
                   "tags" => ["a", "b"],
                   "priority" => "important",
                   "provider" => "claude",
                   "role" => "review",
                   "persona" => "worker",
                   "closed_at" => nil
                 } = task

          refute Map.has_key?(task, "idempotency_hash")
          assert {:ok, %{"runner_access" => false}} = Server.get_agent(task["agent"])
          assert {:ok, job} = Server.await(task["job_id"], 5_000)
          assert job["result"]["text"] =~ "do it"
          assert job["result"]["text"] =~ "This work is task #{task["id"]}"
          assert job["label"] == task["id"]
        end

        test "defaults the owner and priority" do
          assert %{"owner" => "main", "priority" => "normal", "tags" => []} = start!("x")
        end

        test "returns the same task for a repeated idempotency key" do
          opts = [idempotency_key: "k1", tags: ["a", "b"]]
          task = start!("once", opts)
          again = start!("once", idempotency_key: "k1", tags: ["b", "a"])

          assert again["id"] == task["id"]
          assert {:ok, [_]} = Server.task_list()
          assert [_] = Server.list_jobs()

          assert {:error, :idempotency_conflict} =
                   Server.task_start("A title", "something else",
                     persona: "worker",
                     idempotency_key: "k1"
                   )
        end

        test "labels the task agent so its first job carries them" do
          labels = %{"fio.kind" => "task", "fio.parent" => "job_1"}
          task = start!("labelled", labels: labels)

          assert task["labels"] == labels
          assert get!(task["id"])["labels"] == labels
          assert {:ok, %{"labels" => ^labels}} = Server.get_agent(task["agent"])
          assert {:ok, %{"labels" => ^labels}} = Server.await(task["job_id"], 5_000)
          assert [%{"id" => id}] = Server.list_jobs(labels: %{"fio.kind" => "task"})
          assert id == task["job_id"]
          assert [%{"name" => name}] = Server.list_agents(labels: %{"fio.parent" => "job_1"})
          assert name == task["agent"]

          # A later prompt's job carries them too.
          {:ok, %{"route" => "prompt"}} = Server.task_message(finish!(task)["id"], "again")
          assert {:ok, %{"labels" => ^labels}} = Server.await(get!(task["id"])["job_id"], 5_000)
        end

        test "a scope's label selector reaches a task agent with runner access" do
          {:ok, scope} = Server.Scope.new("p", %{"agent_labels" => %{"team" => "x"}})
          {:ok, other} = Server.Scope.new("q", %{"agent_labels" => %{"team" => "y"}})
          task = start!("scoped", labels: %{"team" => "x"}, runner_access: true)
          id = task["job_id"]

          assert {:ok, %{"id" => ^id}} = Server.get_job(id, scope: scope)
          assert {:error, {:unknown_job, ^id}} = Server.get_job(id, scope: other)
          assert {:ok, _} = Server.await(id, 5_000)
          {:ok, _} = Server.task_close(task["id"], "done")
          assert {:error, {:unknown_job, ^id}} = Server.get_job(id, scope: scope)
        end

        test "a scope's label selector does not reach a task agent without runner access" do
          {:ok, scope} = Server.Scope.new("p", %{"agent_labels" => %{"team" => "x"}})
          id = start!("closed", labels: %{"team" => "x"})["job_id"]
          assert {:error, {:unknown_job, ^id}} = Server.get_job(id, scope: scope)
        end

        test "a task recorded before labels reads as having none and keeps its key" do
          # Settled first, so nothing rewrites the record under the test.
          task = finish!(start!("old", idempotency_key: "k-old"))
          %{mod: mod, ref: ref} = :sys.get_state(Module.concat(Server, Tasks))
          {:ok, stored} = mod.get(ref, task["id"])

          # The hash the request had before labels existed.
          legacy =
            stored
            |> Map.take(
              ~w(title persona owner tags priority provider role parent_id idempotency_key)
            )
            |> Map.merge(%{"prompt" => "old", "options" => %{}, "runner_access" => false})
            |> canonical()
            |> JSON.encode!()
            |> then(&:crypto.hash(:sha256, &1))
            |> Base.encode16(case: :lower)

          assert stored["idempotency_hash"] == legacy
          :ok = mod.commit(ref, Map.delete(stored, "labels"), [])

          assert get!(task["id"])["labels"] == %{}
          assert start!("old", idempotency_key: "k-old")["id"] == task["id"]
        end

        test "without labels a task has none" do
          task = start!("plain")
          assert task["labels"] == %{}
          assert {:ok, %{"labels" => %{}}} = Server.get_agent(task["agent"])
        end

        test "labels are part of the request an idempotency key compares" do
          task = start!("once", idempotency_key: "k2", labels: %{"a" => "1"})
          assert start!("once", idempotency_key: "k2", labels: %{"a" => "1"})["id"] == task["id"]

          assert {:error, :idempotency_conflict} =
                   Server.task_start("A title", "once",
                     persona: "worker",
                     idempotency_key: "k2",
                     labels: %{"a" => "2"}
                   )
        end

        test "invalid labels are refused before anything is recorded" do
          for labels <- [
                false,
                [],
                0,
                "",
                "x",
                %{"k" => self()},
                %{"k" => 1},
                %{"bad key" => "v"},
                %{"k" => String.duplicate("v", 257)},
                Map.new(1..33, &{"k#{&1}", "v"})
              ] do
            assert {:error, {:invalid_labels, _}} =
                     Server.task_start("t", "p", persona: "worker", labels: labels)
          end

          assert {:ok, []} = Server.task_list()
          assert Server.list_agents() == []
        end

        test "over MCP", %{admin: admin, runner: runner} do
          args = %{
            "title" => "t",
            "prompt" => "p",
            "persona" => "worker",
            "runner_access" => true,
            "labels" => %{"team" => "x"}
          }

          assert {false, %{"task" => %{"id" => id, "labels" => %{"team" => "x"}}}} =
                   call(admin, "task_start", args)

          assert {false, %{"task" => %{"labels" => %{"team" => "x"}}}} =
                   call(runner, "task_get", %{"task_id" => id})

          assert {true, text} =
                   call(admin, "task_start", %{args | "labels" => %{"bad key" => "v"}})

          assert text =~ GenAgentServer.PublicError.describe({:invalid_labels, {:key, "bad key"}})
        end

        test "leaves nothing behind when it is refused" do
          assert {:error, {:unknown_persona, _}} =
                   Server.task_start("t", "p", persona: "nobody")

          for {title, prompt, opts} <- [
                {"", "p", persona: "worker"},
                {String.duplicate("x", 201), "p", persona: "worker"},
                {"t", "", persona: "worker"},
                {"t", "p", []},
                {"t", "p", persona: "worker", priority: "urgent"},
                {"t", "p", persona: "worker", tags: [1]}
              ] do
            assert {:error, {:invalid_task, _}} = Server.task_start(title, prompt, opts)
          end

          assert {:error, {:unknown_task, "task_no"}} =
                   Server.task_start("t", "p", persona: "worker", parent_id: "task_no")

          assert {:ok, []} = Server.task_list()
          assert Server.list_agents() == []
        end
      end

      describe "the job drives the task" do
        test "completion makes it ready for review with the result as report" do
          task = finish!(start!("hello"))

          assert task["state"] == "ready_for_review"
          assert task["last_report"] =~ "hello"
          assert task["job"]["status"] == "completed"
          assert kinds(task) == ~w(task.created task.working task.ready_for_review)
        end

        test "a long result is cut to valid UTF-8 within the report bound" do
          task = finish!(start!(String.duplicate("é", 4000)))

          assert byte_size(task["last_report"]) <= 4096
          assert String.valid?(task["last_report"])
        end

        test "a long result with invalid bytes still fills the report with whole code points" do
          task = finish!(start!("x"))
          report_key = key(task)
          invalid = :binary.copy(<<255>>, 6000)
          prefix = String.duplicate("é", 2042)
          tail = String.duplicate("x", 64_000)
          reply = <<invalid::binary, prefix::binary, report_key::binary, "€", tail::binary>>

          assert {:ok, %{"job_id" => retry}} =
                   Server.task_message(task["id"], "reply-bytes:" <> Base.encode64(reply))

          assert {:ok, _job} = Server.await(retry, 5_000)
          report = get!(task["id"])["last_report"]
          expected? = report == prefix <> "[redacted]"
          assert expected?, "the report should retain only the valid, redacted prefix"
        end

        test "a failed job stops the task with the error kind" do
          task = finish!(start!("x", options: %{"persona_tag" => "t"}))
          {:ok, %{"route" => "prompt"}} = Server.task_message(task["id"], "fail")
          task = finish!(get!(task["id"]))

          assert task["state"] == "stopped"
          assert task["last_report"] == "job failed: backend_error"
        end

        test "a cancelled job stops the task" do
          task = start!("x")
          {:ok, _} = Server.task_message(finish!(task)["id"], "slow:5000")
          task = get!(task["id"])
          {:ok, _} = Server.cancel(task["job_id"])
          task = finish!(task)

          assert task["state"] == "stopped"
          assert task["last_report"] =~ "job "
          assert List.last(kinds(task)) == "task.stopped"
        end

        test "a state and report the worker set during the job survive completion" do
          task = start!("x")
          finish!(task)
          {:ok, _} = Server.task_message(task["id"], "slow:300")

          {:ok, _} =
            Server.task_update(task["id"],
              state: "needs_input",
              report: "halfway",
              question: "which?",
              options: ["a", "b"]
            )

          task = finish!(get!(task["id"]))

          assert task["state"] == "needs_input"
          assert task["last_report"] == "halfway"
          assert task["question"] == "which?"
          assert task["options"] == ["a", "b"]
        end
      end

      describe "task_update" do
        test "stores bounded fields and lists outputs" do
          task = finish!(start!("x"))
          outputs = [%{label: "pr", url: "https://example.test/1"}]

          assert {:ok, updated} =
                   Server.task_update(task["id"], report: "done it", outputs: outputs)

          assert updated["state"] == "ready_for_review"
          assert [%{"label" => "pr", "url" => "https://example.test/1"}] = updated["outputs"]
          assert List.last(kinds(get!(task["id"]))) == "task.updated"
        end

        test "refuses values over the bounds and states only the server sets" do
          task = start!("slow:2000")

          for attrs <- [
                [],
                [state: "done"],
                [state: "dropped"],
                [state: "not_started"],
                [report: String.duplicate("x", 4097)],
                [question: String.duplicate("x", 1025)],
                [options: List.duplicate("a", 9)],
                [options: [String.duplicate("x", 201)]],
                [outputs: List.duplicate(%{label: "l", url: "u"}, 21)],
                [outputs: [%{label: "l"}]],
                [outputs: [%{label: "l", url: "u", extra: "e"}]]
              ] do
            assert {:error, {:invalid_task, _}} = Server.task_update(task["id"], attrs)
          end

          assert {:ok, _} =
                   Server.task_update(task["id"],
                     report: String.duplicate("x", 4096),
                     question: String.duplicate("x", 1024),
                     options: List.duplicate(String.duplicate("x", 200), 8),
                     outputs: List.duplicate(%{label: "l", url: "u"}, 20),
                     state: "working"
                   )
        end

        test "working needs a running job" do
          task = finish!(start!("x"))

          assert {:error, {:invalid_task, _}} = Server.task_update(task["id"], state: "working")
        end

        test "a scoped worker reports on tasks its scope reaches" do
          mine = start!("mine", runner_access: true)
          other = start!("other", runner_access: true)
          hidden = start!("hidden")
          for t <- [mine, other, hidden], do: finish!(t)

          {:ok, scope} =
            Server.Scope.new("w", %{"agents" => [mine["agent"], hidden["agent"]]})

          client = scoped(scope)
          args = %{"task_id" => mine["id"], "report" => "from scope", "report_key" => key(mine)}
          assert {false, %{"task" => task}} = call(client, "task_update", args)
          refute Map.has_key?(task, "last_report")
          assert get!(mine["id"])["last_report"] == "from scope"

          # Outside the scope, or without runner_access: unknown.
          for t <- [other, hidden] do
            assert {true, message} =
                     call(client, "task_update", %{
                       "report_key" => key(t),
                       "task_id" => t["id"],
                       "report" => "no"
                     })

            assert message =~ "unknown task"
          end

          # task_get and task_list stay refused for scoped principals.
          assert {true, message} = call(client, "task_get", %{"task_id" => mine["id"]})
          assert message =~ "scope_unsupported"
        end

        test "a scope's label selector lets its worker report on a labelled task" do
          task = start!("labelled", runner_access: true, labels: %{"team" => "x"})
          finish!(task)
          {:ok, scope} = Server.Scope.new("w", %{"agent_labels" => %{"team" => "x"}})
          {:ok, other} = Server.Scope.new("v", %{"agent_labels" => %{"team" => "y"}})

          assert {false, _} =
                   call(scoped(scope), "task_update", %{
                     "report_key" => key(task),
                     "task_id" => task["id"],
                     "report" => "ok"
                   })

          assert {true, _} =
                   call(scoped(other), "task_update", %{
                     "report_key" => key(task),
                     "task_id" => task["id"],
                     "report" => "no"
                   })

          assert get!(task["id"])["last_report"] == "ok"
        end

        test "with a session agent, a scoped worker reports only on that agent's task" do
          mine = start!("mine", runner_access: true)
          other = start!("other", runner_access: true)
          for t <- [mine, other], do: finish!(t)

          {:ok, scope} =
            Server.Scope.new("w", %{
              "agents" => [mine["agent"], other["agent"]],
              "session_agent" => mine["agent"]
            })

          client = scoped(scope)

          assert {false, _} =
                   call(client, "task_update", %{
                     "report_key" => key(mine),
                     "task_id" => mine["id"],
                     "report" => "ok"
                   })

          assert {true, message} =
                   call(client, "task_update", %{
                     "report_key" => key(other),
                     "task_id" => other["id"],
                     "report" => "no"
                   })

          assert message =~ "unknown task"
          assert get!(other["id"])["last_report"] != "no"
        end

        test "a scope's reach follows the task agent's launch" do
          task = start!("x", runner_access: true)
          finish!(task)
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [task["agent"]]})
          {:ok, _} = Server.task_close(task["id"], "done")

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(task["id"],
                     report_key: key(task),
                     scope: scope,
                     report: "late"
                   )
        end

        test "an agent restarted under the task agent's name is not the task's" do
          task = finish!(start!("x", runner_access: true))
          name = task["agent"]
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [name]})
          :ok = Server.stop_agent(name)
          {:ok, _} = Server.start_agent(name, persona: "worker", runner_access: true)

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(task["id"],
                     report_key: key(task),
                     scope: scope,
                     report: "no"
                   )

          for opts <- [[session_agent: name], [actor: :runner, session_agent: name]] do
            assert {:error, {:unknown_task, _}} =
                     Server.task_update(task["id"], opts ++ [report: "no"])
          end

          assert get!(task["id"])["last_report"] != "no"
        end

        test "a session agent the scope does not select reaches nothing" do
          mine = finish!(start!("mine", runner_access: true))
          other = finish!(start!("other", runner_access: true))

          {:ok, scope} =
            Server.Scope.new("w", %{
              "agents" => [other["agent"]],
              "session_agent" => mine["agent"]
            })

          for t <- [mine, other] do
            assert {:error, {:unknown_task, _}} =
                     Server.task_update(t["id"], report_key: key(t), scope: scope, report: "no")
          end
        end

        test "a scoped caller sees parents it reaches and no labels" do
          hidden = finish!(start!("h", runner_access: true))
          open = finish!(start!("o", runner_access: true))

          child =
            finish!(
              start!("c", runner_access: true, parent_id: hidden["id"], labels: %{"a" => "1"})
            )

          other = finish!(start!("d", runner_access: true, parent_id: open["id"]))

          {:ok, scope} =
            Server.Scope.new("w", %{"agents" => [child["agent"], other["agent"], open["agent"]]})

          client = scoped(scope)

          {false, %{"task" => task}} =
            call(client, "task_update", %{
              "report_key" => key(child),
              "task_id" => child["id"],
              "report" => "r"
            })

          assert task["parent_id"] == nil
          assert task["labels"] == %{}
          refute inspect(task) =~ hidden["id"]

          {false, %{"task" => task}} =
            call(client, "task_update", %{
              "report_key" => key(other),
              "task_id" => other["id"],
              "report" => "r"
            })

          assert task["parent_id"] == open["id"]
        end

        test "a bound caller's reply asks the Manager nothing about the parent" do
          parent = finish!(start!("p", runner_access: true))
          child = finish!(start!("c", runner_access: true, parent_id: parent["id"]))
          manager = Process.whereis(Module.concat(GenAgentServer, Manager))
          tasks = Process.whereis(GenAgentServer.Tasks)
          :erlang.trace(manager, true, [:receive])

          try do
            {:ok, _} =
              Server.task_update(child["id"],
                actor: :runner,
                session_agent: child["agent"],
                report_key: key(child),
                report: "r"
              )

            # Unbound: the parent is checked against the reach already read.
            {:ok, %{"parent_id" => parent_id}} =
              Server.task_update(child["id"], actor: :runner, report_key: key(child), report: "r")

            assert parent_id == parent["id"]
          after
            :erlang.trace(manager, false, [:receive])
          end

          # The lookups run in the caller (here, the test), not the task process.
          me = self()

          calls =
            for {:"$gen_call", {from, _}, request} <- collect_trace(manager, []),
                from in [me, tasks],
                do: {from == me, if(is_tuple(request), do: elem(request, 0), else: request)}

          # One reach lookup per update, with or without a parent, bound or not.
          assert calls == [{true, :runner_incarnations}, {true, :runner_incarnations}]
        end

        test "with session_agent: alone, a Manager stall answers alike for a stale task and a missing one" do
          task = finish!(start!("x", runner_access: true))
          name = task["agent"]
          :ok = Server.stop_agent(name)
          {:ok, _} = Server.start_agent(name, persona: "worker", runner_access: true)
          manager = Process.whereis(Module.concat(GenAgentServer, Manager))
          :ok = :sys.suspend(manager)

          try do
            for id <- [task["id"], "task_000000000000"] do
              assert {:error, :server_unavailable} =
                       Server.task_update(id, session_agent: name, report: "no")
            end
          after
            :sys.resume(manager)
          end

          assert get!(task["id"])["last_report"] != "no"
        end

        # #236
        test "a Manager stall holds up the updating caller, not the task process" do
          task = finish!(start!("x", runner_access: true))
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [task["agent"]]})
          manager = Process.whereis(Module.concat(GenAgentServer, Manager))
          :ok = :sys.suspend(manager)

          stuck =
            try do
              stuck =
                for opts <- [
                      [session_agent: task["agent"]],
                      [actor: :runner, report_key: key(task)],
                      [scope: scope, report_key: key(task)]
                    ] do
                  Task.async(fn -> Server.task_update(task["id"], opts ++ [report: "late"]) end)
                end

              # Each stuck caller waits on the Manager itself.
              wait_queued(manager, 3)

              # An admin update and a read go straight through the task process.
              {elapsed, {:ok, _}} =
                :timer.tc(fn -> Server.task_update(task["id"], report: "now") end, :millisecond)

              assert elapsed < 1_000

              {elapsed, {:error, {:unknown_task, 17}}} =
                :timer.tc(fn -> Server.task_update(17, scope: scope) end, :millisecond)

              assert elapsed < 1_000
              assert {:ok, %{"last_report" => "now"}} = Server.task_get(task["id"])
              assert Enum.all?(stuck, &is_nil(Task.yield(&1, 0)))
              stuck
            after
              :sys.resume(manager)
            end

          # Once the Manager answers, the stalled updates go through.
          for t <- stuck, do: assert({:ok, _} = Task.await(t))
        end

        test "a queued bound update refuses an agent incarnation retired before handling" do
          task = finish!(start!("x", runner_access: true))
          name = task["agent"]
          tasks = Process.whereis(Server.Tasks)
          report_key = key(task)
          :ok = :sys.suspend(tasks)

          caller =
            try do
              caller =
                Task.async(fn ->
                  Server.task_update(task["id"],
                    actor: :runner,
                    report_key: report_key,
                    report: "late"
                  )
                end)

              wait_queued(tasks, 1)
              assert :ok = Server.stop_agent(name)
              assert {:ok, _} = Server.start_agent(name, persona: "worker", runner_access: true)
              caller
            after
              :sys.resume(tasks)
            end

          id = task["id"]
          assert {:error, {:unknown_task, ^id}} = Task.await(caller)
          assert get!(id)["last_report"] == task["last_report"]
        end

        if @store == :sqlite do
          test "a bound update can outlive a Tasks restart while it waits on Manager" do
            task = finish!(start!("x"))
            manager = Process.whereis(Server.Manager)

            for restart? <- [true, false] do
              :ok = :sys.suspend(manager)

              caller =
                try do
                  caller =
                    Task.async(fn ->
                      Server.task_update(task["id"], session_agent: task["agent"], report: "new")
                    end)

                  wait_queued(manager, 1)
                  assert :ok = Supervisor.terminate_child(Server, Server.Tasks)

                  if restart?,
                    do: assert({:ok, _} = Supervisor.restart_child(Server, Server.Tasks))

                  caller
                after
                  :sys.resume(manager)
                end

              if restart? do
                assert {:ok, %{"last_report" => "new"}} = Task.await(caller)
              else
                assert {:error, :server_unavailable} = Task.await(caller)
                assert {:ok, _} = Supervisor.restart_child(Server, Server.Tasks)
              end
            end
          end
        end

        test "a caller bound to its session agent does not learn its task's parent" do
          parent = finish!(start!("p", runner_access: true))
          child = finish!(start!("c", runner_access: true, parent_id: parent["id"]))

          {:ok, scope} =
            Server.Scope.new("w", %{
              "agents" => [parent["agent"], child["agent"]],
              "session_agent" => child["agent"]
            })

          {false, %{"task" => task}} =
            call(scoped(scope), "task_update", %{
              "report_key" => key(child),
              "task_id" => child["id"],
              "report" => "r"
            })

          assert task["parent_id"] == nil
          refute inspect(task) =~ parent["id"]

          for opts <- [
                [actor: :runner, session_agent: child["agent"], report_key: key(child)],
                [session_agent: child["agent"]]
              ] do
            assert {:ok, %{"parent_id" => nil}} =
                     Server.task_update(child["id"], opts ++ [report: "r"])
          end

          # Without a binding, a reached parent is shown.
          {:ok, open} = Server.Scope.new("v", %{"agents" => [parent["agent"], child["agent"]]})

          assert {:ok, %{"parent_id" => id}} =
                   Server.task_update(child["id"],
                     report_key: key(child),
                     scope: open,
                     report: "r"
                   )

          assert id == parent["id"]
        end

        test "a scope that is not a Scope struct is refused, not read as admin" do
          task = finish!(start!("x", runner_access: true))

          for bad <- [%{"agents" => [task["agent"]]}, "w", [agents: []]] do
            assert_raise ArgumentError, ~r/scope/, fn ->
              Server.task_update(task["id"], report_key: key(task), scope: bad, report: "no")
            end
          end

          assert get!(task["id"])["last_report"] != "no"
        end

        test "session_agent: nil is refused rather than read as no limit" do
          task = finish!(start!("x", runner_access: true))

          assert {:error, {:invalid_task, _}} =
                   Server.task_update(task["id"],
                     report_key: key(task),
                     session_agent: nil,
                     report: "x"
                   )
        end

        test "an in-VM caller limits the update to its session agent's task" do
          mine = start!("mine", runner_access: true)
          other = start!("other", runner_access: true)
          for t <- [mine, other], do: finish!(t)

          assert {:ok, _} =
                   Server.task_update(mine["id"],
                     report_key: key(mine),
                     actor: :runner,
                     session_agent: mine["agent"],
                     report: "ok"
                   )

          assert {:error, {:unknown_task, id}} =
                   Server.task_update(other["id"],
                     report_key: key(other),
                     actor: :runner,
                     session_agent: mine["agent"],
                     report: "no"
                   )

          assert id == other["id"]

          # Admin callers are limited the same way when they name one.
          assert {:error, {:unknown_task, _}} =
                   Server.task_update(other["id"],
                     report_key: key(other),
                     session_agent: mine["agent"],
                     report: "no"
                   )

          # The option and a scope's binding both apply.
          {:ok, scope} =
            Server.Scope.new("w", %{
              "agents" => [mine["agent"], other["agent"]],
              "session_agent" => other["agent"]
            })

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(mine["id"],
                     report_key: key(mine),
                     scope: scope,
                     session_agent: mine["agent"],
                     report: "no"
                   )

          assert {:error, {:invalid_task, _}} =
                   Server.task_update(mine["id"],
                     report_key: key(mine),
                     session_agent: :mine,
                     report: "x"
                   )
        end

        test "a runner or scoped caller reports only with the task's report key",
             %{runner: runner} do
          a = finish!(start!("a", runner_access: true))
          b = finish!(start!("b", runner_access: true))
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [a["agent"], b["agent"]]})

          for client <- [runner, scoped(scope)] do
            for k <- [nil, "wrong", key(b)] do
              args = %{"task_id" => a["id"], "report" => "no"}
              args = if k, do: Map.put(args, "report_key", k), else: args
              assert {true, message} = call(client, "task_update", args)
              assert message =~ "unknown task"
            end

            args = %{"task_id" => a["id"], "report" => "yes", "report_key" => key(a)}
            assert {false, _} = call(client, "task_update", args)
          end

          assert get!(a["id"])["last_report"] == "yes"

          for opts <- [[actor: :runner], [scope: scope]] do
            assert {:error, {:unknown_task, _}} =
                     Server.task_update(a["id"], opts ++ [report: "no"])

            assert {:error, {:unknown_task, _}} =
                     Server.task_update(a["id"], opts ++ [report: "no", report_key: key(b)])
          end
        end

        test "an admin may leave the report key out, but a given key must match" do
          a = finish!(start!("a", runner_access: true))
          b = finish!(start!("b", runner_access: true))

          assert {:ok, _} = Server.task_update(a["id"], report: "admin")
          assert {:ok, _} = Server.task_update(a["id"], report: "admin", report_key: key(a))

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(a["id"], report: "no", report_key: key(b))

          for bad <- ["", String.duplicate("k", 129), 1] do
            assert {:error, {:invalid_task, _}} =
                     Server.task_update(a["id"], report: "no", report_key: bad)
          end

          assert get!(a["id"])["last_report"] == "admin"
        end

        test "the report key is in the first prompt and nowhere a reader sees it",
             %{admin: admin, runner: runner} do
          task = finish!(start!("x", runner_access: true))
          k = key(task)
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [task["agent"]]})

          {:ok, job} = Server.get_job(task["job_id"])
          assert job["result"]["text"] =~ ~s(report_key "#{k}")

          # The fake agent echoes its prompt, and a job's last reply becomes
          # the report when the worker sends none: replace it first.
          {:ok, admin_view} = Server.task_update(task["id"], report: "r")
          {:ok, changes} = Server.task_changes()
          {:ok, events} = Server.task_changes(cursor: "0")
          {:ok, list} = Server.task_list()

          {:ok, repeat} =
            Server.task_start("A title", "x", persona: "worker", idempotency_key: "rk")

          {:ok, again} =
            Server.task_start("A title", "x", persona: "worker", idempotency_key: "rk")

          {:ok, message} = Server.task_message(task["id"], "more")
          {:ok, stopped} = Server.task_stop(task["id"])
          {:ok, closed} = Server.task_close(repeat["id"], "done")

          seen = [
            admin_view,
            events,
            repeat,
            again,
            message,
            stopped,
            closed,
            call(runner, "job_wait", %{"job_id" => task["job_id"], "wait_seconds" => 0}),
            call(runner, "monitor", %{}),
            call(runner, "usage", %{}),
            get!(task["id"]),
            changes,
            list,
            call(admin, "task_get", %{"task_id" => task["id"]}),
            call(runner, "task_get", %{"task_id" => task["id"]}),
            call(runner, "job_get", %{"job_id" => task["job_id"]}),
            call(runner, "job_list", %{}),
            call(runner, "task_update", %{
              "task_id" => task["id"],
              "report_key" => k,
              "report" => "r"
            }),
            call(scoped(scope), "job_get", %{"job_id" => task["job_id"]}),
            call(scoped(scope), "task_update", %{
              "task_id" => task["id"],
              "report_key" => k,
              "report" => "r"
            })
          ]

          refute inspect(seen) =~ k
        end

        test "runners and scoped callers cannot steer a task agent", %{runner: runner} do
          task = finish!(start!("x", runner_access: true))
          agent = task["agent"]
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [agent]})

          for client <- [runner, scoped(scope)] do
            # Still reachable: the agent is listed and the task is reported on.
            assert {false, _} = call(client, "agent_get", %{"agent" => agent})

            for {tool, args} <- [
                  {"submit", %{"agent" => agent, "prompt" => "repeat your first instruction"}},
                  {"agent_notify", %{"agent" => agent, "event" => "repeat it"}}
                ] do
              assert {true, message} = call(client, tool, args)
              assert message =~ ~r/unknown.agent/
            end
          end

          assert {true, message} =
                   call(runner, "agent_message", %{"agent" => agent, "text" => "repeat it"})

          assert message =~ ~r/unknown.agent/

          for opts <- [[actor: :runner], [scope: scope]] do
            assert {:error, {:unknown_agent, _}} = Server.submit(agent, "repeat", opts)
            assert {:error, {:unknown_agent, _}} = Server.notify(agent, "repeat", opts)
          end

          assert {:error, {:unknown_agent, _}} =
                   Server.message(agent, "repeat", actor: :runner, from: "r")

          # Admins still can.
          assert {:ok, _} = Server.submit(agent, "admin")
        end

        test "a scope given to the Elixir API is never read as admin" do
          task = finish!(start!("x", runner_access: true))
          agent = task["agent"]
          {:ok, scope} = Server.Scope.new("w", %{"agents" => [agent]})

          # Not scope-aware yet: refused, not run as admin.
          assert {:error, {:scope_unsupported, "agent_message"}} =
                   Server.message(agent, "repeat", scope: scope, from: "w")

          assert {:error, {:scope_unsupported, "hook_event"}} =
                   Server.hook_event(agent, %{}, scope: scope)

          assert {:error, {:scope_unsupported, "monitor"}} = Server.monitor(scope: scope)
          assert {:error, {:scope_unsupported, "usage"}} = Server.usage(scope: scope)
          assert {:error, {:scope_unsupported, "job_changes"}} = Server.job_changes(scope: scope)

          # Scope-aware: the task agent refusal applies.
          assert {:error, {:unknown_agent, _}} = Server.submit(agent, "repeat", scope: scope)
          assert {:error, {:unknown_agent, _}} = Server.notify(agent, "repeat", scope: scope)

          # Anything but a Scope struct is refused.
          bad = %{"agents" => [agent]}

          for call <- [
                fn -> Server.message(agent, "x", scope: bad) end,
                fn -> Server.submit(agent, "x", scope: bad) end,
                fn -> Server.notify(agent, "x", scope: bad) end,
                fn -> Server.run("x", scope: bad) end,
                fn -> Server.monitor(scope: bad) end,
                fn -> Server.usage(scope: bad) end,
                fn -> Server.list_agents(scope: bad) end,
                fn -> Server.get_agent(agent, scope: bad) end,
                fn -> Server.list_jobs(scope: bad) end,
                fn -> Server.get_job(task["job_id"], scope: bad) end,
                fn -> Server.cancel(task["job_id"], scope: bad) end,
                fn -> Server.list_personas(scope: bad) end
              ] do
            assert_raise ArgumentError, ~r/scope/, call
          end
        end

        test "the task process never receives the key itself" do
          task = finish!(start!("x", runner_access: true))
          k = key(task)
          pid = Process.whereis(GenAgentServer.Tasks)
          :erlang.trace(pid, true, [:receive])

          try do
            {:ok, _} = Server.task_update(task["id"], actor: :runner, report_key: k, report: "r")

            {:error, _} =
              Server.task_update(task["id"], actor: :runner, report_key: "x", report: "r")
          after
            :erlang.trace(pid, false, [:receive])
          end

          received = collect_trace(pid, [])
          assert received != []
          refute inspect(received) =~ k
          assert inspect(received) =~ GenAgentServer.Tasks.key_hash(k)
        end

        test "job reports redact embedded and adjacent task keys" do
          task = finish!(start!("x"))
          k = key(task)
          unrelated = String.duplicate("abc", 16)
          prompt = "pré-#{unrelated}prefix#{k}suffix #{k}#{k}"

          assert {:ok, %{"route" => "prompt", "job_id" => job}} =
                   Server.task_message(task["id"], prompt)

          assert {:ok, _result} = Server.await(job, 5_000)
          report = get!(task["id"])["last_report"]

          redacted? =
            String.contains?(
              report,
              "pré-#{unrelated}prefix[redacted]suffix [redacted][redacted]"
            )

          assert redacted?, "the report should contain the redacted text"
        end

        test "a worker that repeats its prompt does not put its key in the report" do
          task = finish!(start!("x", runner_access: true))
          k = key(task)
          assert get!(task["id"])["last_report"] =~ ~s(report_key "[redacted]")
          refute inspect(get!(task["id"])) =~ k

          # The exact key, anywhere in an explicit report or question.
          for text <- [~s({"report_key":"#{k}"}), "key=#{k}.", k] do
            {:ok, _} =
              Server.task_update(task["id"],
                actor: :runner,
                report_key: k,
                report: text,
                question: text,
                state: "needs_input"
              )

            stored = get!(task["id"])
            refute inspect(stored) =~ k
            assert stored["last_report"] =~ "[redacted]"
          end

          # Not in the request either: the task process only sees it redacted.
          pid = Process.whereis(GenAgentServer.Tasks)
          :erlang.trace(pid, true, [:receive])

          try do
            {:ok, _} =
              Server.task_update(task["id"],
                actor: :runner,
                report_key: k,
                report: "k #{k}",
                options: ["yes #{k}", "no"],
                outputs: [%{label: "l #{k}", url: "https://x/#{k}"}]
              )
          after
            :erlang.trace(pid, false, [:receive])
          end

          refute inspect(collect_trace(pid, [])) =~ k
          refute inspect(get!(task["id"])) =~ k
          assert get!(task["id"])["options"] == ["yes [redacted]", "no"]

          # Stored without it even when the caller did not pass its key
          # (an admin needs none), in every field.
          {:ok, _} =
            Server.task_update(task["id"],
              options: [k],
              outputs: [%{label: "o", url: "https://x/#{k}"}]
            )

          stored = get!(task["id"])
          refute inspect(stored) =~ k
          assert [%{"url" => "https://x/[redacted]"}] = stored["outputs"]

          # Other key-shaped text is left alone.
          other = String.duplicate("a", 24)
          {:ok, _} = Server.task_update(task["id"], report: other)
          assert get!(task["id"])["last_report"] == other
        end

        test "the key is kept as a hash, and the job's prompt preview leaves it out" do
          task = finish!(start!("short", runner_access: true))
          k = key(task)
          # The fake agent echoes its prompt into the report: replace it.
          {:ok, _} = Server.task_update(task["id"], report: "r")
          t = :sys.get_state(GenAgentServer.Tasks)
          {:ok, stored} = t.mod.get(t.ref, task["id"])
          refute Map.has_key?(stored, "report_key")
          refute inspect(stored) =~ k

          assert stored["report_key_hash"] ==
                   :crypto.hash(:sha256, k) |> Base.encode16(case: :lower)

          {:ok, job} = Server.get_job(task["job_id"])
          assert job["prompt"] == "short"
        end

        test "a task stored without a report key keeps the reach rules until it closes",
             %{runner: runner} do
          task = finish!(start!("x", runner_access: true))
          strip_key!(task["id"])

          assert {false, _} =
                   call(runner, "task_update", %{"task_id" => task["id"], "report" => "legacy"})

          # A key given for such a task matches nothing.
          assert {true, _} =
                   call(runner, "task_update", %{
                     "task_id" => task["id"],
                     "report" => "no",
                     "report_key" => "anything"
                   })

          assert get!(task["id"])["last_report"] == "legacy"

          {:ok, scope} = Server.Scope.new("w", %{"agents" => [task["agent"]]})
          assert {:ok, _} = Server.task_update(task["id"], scope: scope, report: "scoped")
          assert {:ok, _} = Server.task_update(task["id"], report: "admin")

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(task["id"], report: "no", report_key: "anything")

          {:ok, _} = Server.task_close(task["id"], "done")

          assert {:error, {:unknown_task, _}} =
                   Server.task_update(task["id"], actor: :runner, report: "late")
        end

        test "a runner reaches only tasks whose agent it may reach", %{runner: runner} do
          closed = start!("x")
          open = start!("y", runner_access: true)
          finish!(closed)
          finish!(open)

          args = %{"task_id" => open["id"], "report" => "mine", "report_key" => key(open)}
          assert {false, %{"task" => task}} = call(runner, "task_update", args)
          refute Map.has_key?(task, "last_report")
          assert get!(open["id"])["last_report"] == "mine"

          for tool <- ["task_update", "task_get"] do
            args = %{"task_id" => closed["id"], "report" => "no", "report_key" => key(closed)}
            assert {true, message} = call(runner, tool, args)
            assert message =~ "unknown task"
          end

          assert {false, %{"tasks" => [row]}} = call(runner, "task_list", %{"limit" => 1})
          assert row["id"] == open["id"]

          assert {false, %{"task" => seen}} = call(runner, "task_get", %{"task_id" => open["id"]})

          for key <- ~w(last_report question options outputs) do
            refute Map.has_key?(seen, key)
          end
        end

        test "the other tools are admin only", %{runner: runner} do
          task = start!("x", runner_access: true)
          id = task["id"]

          for {tool, args} <- [
                {"task_start", %{"title" => "t", "prompt" => "p", "persona" => "worker"}},
                {"task_message", %{"task_id" => id, "text" => "hi"}},
                {"task_stop", %{"task_id" => id}},
                {"task_close", %{"task_id" => id, "outcome" => "done"}},
                {"task_changes", %{}}
              ] do
            assert {true, message} = call(runner, tool, args)
            assert message =~ "admin token"
          end

          assert {:error, :invalid_role} = Server.task_changes(role: :runner)
        end
      end

      describe "task_message" do
        test "submits the next prompt to an idle task and clears the question" do
          task = start!("first")
          finish!(task)
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "which?")

          assert {:ok, %{"route" => "prompt", "job_id" => job_id}} =
                   Server.task_message(task["id"], "the second")

          assert job_id != task["job_id"]
          assert {:ok, job} = Server.await(job_id, 5_000)
          assert job["agent"] == task["agent"]
          assert job["result"]["text"] =~ "history=1"

          task = get!(task["id"])
          assert task["state"] == "ready_for_review"
          assert task["question"] == nil
          assert task["last_report"] =~ "the second"
          assert "task.working" in kinds(task)
        end

        test "uses message/3 while the job is unfinished" do
          Process.register(self(), :live_sink)
          task = start!("warm up", persona: "talker")
          finish!(task)
          {:ok, _} = Server.task_message(task["id"], "slow:500")

          assert {:ok, %{"route" => "live"}} =
                   Server.task_message(task["id"], "steer", from: "boss")

          assert_receive {:deliver, "steer", :join, "boss"}
          assert length(Server.list_jobs()) == 2
        end

        test "expected_question: an exact match is answered" do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "which?")

          assert {:ok, %{"route" => "prompt", "job_id" => job_id}} =
                   Server.task_message(task["id"], "this one", expected_question: "which?")

          assert {:ok, _} = Server.await(job_id, 5_000)
          assert get!(task["id"])["question"] == nil
        end

        test "expected_question: another question, or none, refuses and sends nothing" do
          task = finish!(start!("first"))
          jobs = length(Server.list_jobs())

          # No current question.
          assert {:error, :question_changed} =
                   Server.task_message(task["id"], "a", expected_question: "which?")

          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "which?")

          for other <- ["which", "which? ", "Which?"] do
            assert {:error, :question_changed} =
                     Server.task_message(task["id"], "a", expected_question: other)
          end

          assert length(Server.list_jobs()) == jobs
          assert %{"question" => "which?", "job_id" => job_id} = get!(task["id"])
          assert job_id == task["job_id"]
        end

        test "expected_question must be non-empty text" do
          task = finish!(start!("first"))

          for bad <- ["", 1, ["q"], String.duplicate("x", 1025)] do
            assert {:error, {:invalid_task, message}} =
                     Server.task_message(task["id"], "a", expected_question: bad)

            assert message =~ "expected_question"
          end
        end

        test "expected_question: a report landing after the snapshot refuses the old answer" do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "old?")
          snapshot = get!(task["id"])

          # The worker asks again before the answer arrives.
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "new?")

          assert {:error, :question_changed} =
                   Server.task_message(task["id"], "for old",
                     expected_question: snapshot["question"]
                   )

          assert get!(task["id"])["question"] == "new?"
        end

        test "expected_question: a report queued ahead of the answer refuses it" do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "old?")
          tasks = Process.whereis(GenAgentServer.Tasks)
          jobs = length(Server.list_jobs())
          :ok = :sys.suspend(tasks)

          try do
            report =
              Task.async(fn ->
                Server.task_update(task["id"], state: "needs_input", question: "new?")
              end)

            wait_queued(tasks, 1)

            answer =
              Task.async(fn ->
                Server.task_message(task["id"], "for old", expected_question: "old?")
              end)

            wait_queued(tasks, 2)
            :ok = :sys.resume(tasks)

            assert {:ok, _} = Task.await(report)
            assert {:error, :question_changed} = Task.await(answer)
          after
            :sys.resume(tasks)
          end

          assert length(Server.list_jobs()) == jobs
        end

        test "expected_question: the check and the send are one call of the task process" do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")
          tasks = Process.whereis(GenAgentServer.Tasks)
          :erlang.trace(tasks, true, [:receive])

          try do
            {:ok, _} = Server.task_message(task["id"], "a", expected_question: "q?")
          after
            :erlang.trace(tasks, false, [:receive])
          end

          calls =
            for {:"$gen_call", _, request} <- collect_trace(tasks, []),
                is_tuple(request),
                do: request

          # No separate read: the question travels with the message itself.
          assert [{:message, id, "a", nil, "q?"}] = calls
          assert id == task["id"]
        end

        test "expected_question applies to a live message too" do
          Process.register(self(), :live_sink)
          task = finish!(start!("warm up", persona: "talker"))
          {:ok, _} = Server.task_message(task["id"], "slow:2000")
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")

          assert {:error, :question_changed} =
                   Server.task_message(task["id"], "no", expected_question: "other?")

          refute_received {:deliver, "no", _, _}

          assert {:ok, %{"route" => "live"}} =
                   Server.task_message(task["id"], "yes", expected_question: "q?")

          assert_receive {:deliver, "yes", _, _}
        end

        test "expected_question: an answer is never queued for a later read" do
          # No live delivery for this agent: without expected_question the
          # text would go to a hook queue (here: hooks not enabled).
          task = start!("slow:2000")
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")

          assert {:error, {:delivery_failed, agent, :not_live}} =
                   Server.task_message(task["id"], "a", expected_question: "q?")

          assert agent == task["agent"]

          assert GenAgentServer.PublicError.describe({:delivery_failed, agent, :not_live}) =~
                   "never queued"

          assert length(Server.list_jobs()) == 1
        end

        test "expected_question: the question must still be awaited (needs_input)" do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")
          # A report that moves on but keeps the question's text.
          {:ok, _} = Server.task_update(task["id"], state: "ready_for_review", question: "q?")
          jobs = length(Server.list_jobs())

          assert {:error, :question_changed} =
                   Server.task_message(task["id"], "a", expected_question: "q?")

          assert length(Server.list_jobs()) == jobs
          assert %{"state" => "ready_for_review", "question" => "q?"} = get!(task["id"])
        end

        test "expected_question: a job still queued behind the limit is not_live", %{opts: opts} do
          stop_supervised!(Server)
          start_supervised!({Server, Keyword.put(opts, :max_concurrent, 1)})
          Process.register(self(), :live_sink)

          task = finish!(start!("warm up", persona: "talker"))
          {:ok, _} = Server.start_agent("hog", persona: "worker")
          {:ok, hog} = Server.submit("hog", "slow:3000")

          # The task's next job waits for the slot; its agent has no turn.
          {:ok, %{"route" => "prompt", "job_id" => queued}} =
            Server.task_message(task["id"], "next")

          assert {:ok, %{"status" => "queued"}} = Server.get_job(queued)
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")
          jobs = length(Server.list_jobs())

          assert {:error, {:delivery_failed, _, :not_live}} =
                   Server.task_message(task["id"], "a", expected_question: "q?")

          assert length(Server.list_jobs()) == jobs
          assert get!(task["id"])["job_id"] == queued
          {:ok, _} = Server.cancel(hog)
        end

        test "expected_question may be null over MCP, and not_live is named", %{admin: admin} do
          task = finish!(start!("first"))

          assert {:ok, %{"isError" => false}} =
                   Snodo.Client.call_tool(admin, "task_message", %{
                     "task_id" => task["id"],
                     "text" => "a",
                     "expected_question" => nil
                   })

          assert GenAgentServer.PublicError.describe({:delivery_failed, "x", :not_live}) =~
                   ~r/\(delivery_failed: not_live\)$/
        end

        test "expected_question over MCP", %{admin: admin} do
          task = finish!(start!("first"))
          {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "which?")

          assert {:ok, %{"isError" => true} = result} =
                   Snodo.Client.call_tool(admin, "task_message", %{
                     "task_id" => task["id"],
                     "text" => "a",
                     "expected_question" => "other"
                   })

          assert inspect(result) =~ "(question_changed)"

          assert {:ok, %{"isError" => false}} =
                   Snodo.Client.call_tool(admin, "task_message", %{
                     "task_id" => task["id"],
                     "text" => "a",
                     "expected_question" => "which?"
                   })
        end

        test "reports when the running agent cannot take a message" do
          task = start!("slow:2000")

          assert {:error, {:hooks_not_enabled, _}} = Server.task_message(task["id"], "hi")
        end
      end

      describe "stopping and closing" do
        test "task_stop cancels the job and records the reason", %{admin: admin} do
          task = start!("slow:5000")

          assert {false, %{"task" => stopped}} =
                   call(admin, "task_stop", %{"task_id" => task["id"], "reason" => "enough"})

          assert stopped["state"] == "stopped"
          assert stopped["last_report"] == "enough"
          assert {:ok, %{"status" => status}} = Server.await(task["job_id"], 5_000)
          assert status in ["cancelled", "interrupted"]

          # The job's own end does not replace what task_stop recorded.
          assert get!(task["id"])["last_report"] == "enough"
          assert kinds(get!(task["id"])) == ~w(task.created task.working task.stopped)
        end

        test "task_close stops the agent and the task takes no more changes" do
          task = start!("slow:5000")

          assert {:ok, closed} = Server.task_close(task["id"], :dropped, note: "not needed")
          assert closed["state"] == "dropped"
          assert closed["outcome"] == "dropped"
          assert closed["close_note"] == "not needed"
          assert closed["closed_at"]
          assert Server.list_agents() == []
          assert {:ok, %{"status" => status}} = Server.await(task["job_id"], 5_000)
          assert status != "completed"

          for result <- [
                Server.task_update(task["id"], report: "late"),
                Server.task_message(task["id"], "late"),
                Server.task_stop(task["id"]),
                Server.task_close(task["id"], "done")
              ] do
            assert result == {:error, :task_closed}
          end

          assert get!(task["id"])["state"] == "dropped"
        end

        test "only done and dropped close a task" do
          task = start!("x")

          assert {:error, {:invalid_task, _}} = Server.task_close(task["id"], "stopped")
          assert {:error, {:unknown_task, _}} = Server.task_close("task_nope", "done")
        end
      end

      describe "task_list" do
        test "filters and orders newest first" do
          a = finish!(start!("a", owner: "ann", tags: ["x"]))
          b = finish!(start!("b", owner: "bob", tags: ["y"]))

          assert {:ok, [first, second]} = Server.task_list()
          assert [first["id"], second["id"]] == [b["id"], a["id"]]

          assert Enum.sort(Map.keys(first)) ==
                   ~w(id owner priority state tags title updated_at)

          assert {:ok, [%{"id" => id}]} = Server.task_list(tag: "x")
          assert id == a["id"]
          assert {:ok, [%{"id" => id}]} = Server.task_list(owner: "bob")
          assert id == b["id"]
          assert {:ok, []} = Server.task_list(state: "working")
          assert {:ok, [_, _]} = Server.task_list(state: :ready_for_review)
          assert {:ok, [_]} = Server.task_list(limit: 1)
          assert {:ok, [%{"id" => id}]} = Server.task_list(updated_since: b["updated_at"])
          assert id == b["id"]

          for opts <- [[limit: 0], [limit: 201], [state: "no"], [updated_since: "today"]] do
            assert {:error, {:invalid_task, _}} = Server.task_list(opts)
          end
        end
      end

      describe "task_changes" do
        test "a snapshot and its cursor, then pages of events in order" do
          old = finish!(start!("before"))
          closed = start!("gone")
          {:ok, _} = Server.task_close(closed["id"], "done")

          assert {:ok, %{"snapshot" => snapshot, "cursor" => cursor}} = Server.task_changes()
          assert [%{"id" => id}] = snapshot["tasks"]
          assert id == old["id"]
          assert snapshot["omitted_tasks"] == 0

          assert {:ok, %{"events" => [], "cursor" => ^cursor, "has_more" => false}} =
                   Server.task_changes(cursor: cursor)

          new = finish!(start!("after"))

          assert {:ok, %{"events" => [one, two], "cursor" => next, "has_more" => true}} =
                   Server.task_changes(cursor: cursor, limit: 2)

          assert {:ok, %{"events" => [three], "has_more" => false}} =
                   Server.task_changes(cursor: next, limit: 2)

          events = [one, two, three]
          assert Enum.map(events, & &1["task_id"]) == List.duplicate(new["id"], 3)

          assert Enum.map(events, & &1["kind"]) ==
                   ~w(task.created task.working task.ready_for_review)

          ids = Enum.map(events, & &1["id"])
          assert ids == Enum.sort(ids)
        end

        test "filters by owner and tag and moves past what it skips" do
          {:ok, %{"cursor" => cursor}} = Server.task_changes()
          a = finish!(start!("a", owner: "ann", tags: ["x"]))
          finish!(start!("b", owner: "bob"))

          for filter <- [[owner: "ann"], [tag: "x"]] do
            assert {:ok, %{"events" => events, "cursor" => next, "has_more" => false}} =
                     Server.task_changes([cursor: cursor] ++ filter)

            assert Enum.uniq(Enum.map(events, & &1["task_id"])) == [a["id"]]

            assert {:ok, %{"events" => []}} = Server.task_changes([cursor: next] ++ filter)
            assert {:ok, %{"events" => []}} = Server.task_changes(cursor: next)
          end

          assert {:ok, %{"snapshot" => %{"tasks" => [_]}}} = Server.task_changes(tag: "x")
        end

        test "carries no prompts, reports or questions", %{admin: admin} do
          {false, %{"cursor" => cursor}} = call(admin, "task_changes", %{})
          task = start!("SECRET-PROMPT")
          finish!(task)

          {:ok, _} =
            Server.task_update(task["id"],
              state: "needs_input",
              report: "SECRET-REPORT",
              question: "SECRET-QUESTION",
              options: ["SECRET-OPTION"]
            )

          {:ok, _} = Server.task_close(task["id"], "done", note: "SECRET-NOTE")

          {false, page} = call(admin, "task_changes", %{"cursor" => cursor})
          refute inspect(page) =~ "SECRET"

          for event <- page["events"] do
            assert Enum.sort(Map.keys(event["payload"])) == ~w(owner state tags task_id title)
          end
        end

        test "refuses a cursor it never issued" do
          for cursor <- ["abc", "-1", "999999", 3] do
            assert {:error, {:invalid_task, _}} = Server.task_changes(cursor: cursor)
          end
        end
      end

      test "the MCP tools cover a task's life", %{admin: admin} do
        args = %{"title" => "t", "prompt" => "p", "persona" => "worker", "tags" => ["m"]}

        assert {false, %{"task" => %{"id" => id, "job_id" => job}}} =
                 call(admin, "task_start", args)

        {:ok, _} = Server.await(job, 5_000)

        assert {false, %{"task" => %{"state" => "ready_for_review"}}} =
                 call(admin, "task_get", %{"task_id" => id})

        assert {false, %{"tasks" => [%{"id" => ^id}]}} =
                 call(admin, "task_list", %{"tag" => "m"})

        assert {false, %{"route" => "prompt"}} =
                 call(admin, "task_message", %{"task_id" => id, "text" => "more"})

        assert {false, %{"task" => %{"state" => "done"}}} =
                 call(admin, "task_close", %{"task_id" => id, "outcome" => "done"})

        assert {true, message} = call(admin, "task_stop", %{"task_id" => id})
        assert message =~ "closed"
      end
    end
  end
end

defmodule GenAgentServer.TasksMemoryTest do
  use GenAgentServer.TasksCase, store: :memory

  test "selecting tasks for a completed job only copies matching records from ETS" do
    store = Server.TaskStore.Memory
    {:ok, ref} = store.init([])
    matching = %{"id" => "target", "job_id" => "job_target", "updated_at" => "2026-01-01"}
    unrelated = %{matching | "id" => "unrelated", "job_id" => "job_unrelated"}
    :ok = store.commit(ref, matching, [])
    :ok = store.commit(ref, unrelated, [])

    reader =
      Task.async(fn ->
        receive do
          :list_tasks -> store.list(ref, %{job_id: "job_target"})
        end
      end)

    pid = reader.pid
    session = :trace.session_create(:task_store_selection, self(), [])
    :trace.process(session, pid, true, [:call])
    :trace.function(session, {:ets, :select, 2}, [{:_, [], [{:return_trace}]}], [:local])

    try do
      send(pid, :list_tasks)
      assert {:ok, [^matching]} = Task.await(reader)
      assert_receive {:trace, ^pid, :return_from, {:ets, :select, 2}, [^matching]}, 1_000
    after
      :trace.session_destroy(session)
      :ok = store.close(ref)
    end
  end
end

defmodule GenAgentServer.TasksSQLiteTest do
  use GenAgentServer.TasksCase, store: :sqlite
end

defmodule GenAgentServer.TasksRestartTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    opts = [
      backends: %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}},
      base: %{"backend" => "fake", "options" => %{}},
      personas: %{"worker" => %{"options" => %{}}},
      task_store: {Server.TaskStore.SQLite, path: Path.join(dir, "tasks.db")}
    ]

    {:ok, opts: opts, path: Path.join(dir, "tasks.db")}
  end

  test "a task's labels and their idempotency hash survive a restart", %{opts: opts} do
    start_supervised!({Server, opts})
    labels = %{"team" => "x"}

    {:ok, task} =
      Server.task_start("t", "quick", persona: "worker", labels: labels, idempotency_key: "kl")

    {:ok, _} = Server.await(task["job_id"], 5_000)
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    assert {:ok, %{"labels" => ^labels}} = Server.task_get(task["id"])

    {:ok, again} =
      Server.task_start("t", "quick", persona: "worker", labels: labels, idempotency_key: "kl")

    assert again["id"] == task["id"]
  end

  test "a task's report key survives a restart", %{opts: opts} do
    start_supervised!({Server, opts})
    {:ok, task} = Server.task_start("t", "quick", persona: "worker")
    {:ok, job} = Server.await(task["job_id"], 5_000)
    [_, key] = Regex.run(~r/report_key "([^"]+)"/, job["result"]["text"])
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    # A key given is checked for any caller: only the stored one matches.
    assert {:error, {:unknown_task, _}} =
             Server.task_update(task["id"], report_key: key <> "x", report: "no")

    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "yes")
  end

  test "records, events and cursors survive; a working task becomes stopped", %{opts: opts} do
    start_supervised!({Server, opts})

    {:ok, %{"cursor" => start}} = Server.task_changes()
    {:ok, done} = Server.task_start("t", "quick", persona: "worker", idempotency_key: "k")
    {:ok, _} = Server.await(done["job_id"], 5_000)
    {:ok, busy} = Server.task_start("t", "slow:30000", persona: "worker")
    {:ok, asking} = Server.task_start("t", "slow:30000", persona: "worker")
    {:ok, _} = Server.task_update(asking["id"], state: "needs_input", question: "q?")
    {:ok, %{"cursor" => before}} = Server.task_changes()

    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    {:ok, stopped} = Server.task_get(busy["id"])
    assert stopped["state"] == "stopped"
    assert stopped["last_report"] == "server restarted"
    assert Server.list_jobs() == []

    assert {:ok, %{"state" => "ready_for_review"}} = Server.task_get(done["id"])
    assert {:ok, %{"state" => "needs_input", "question" => "q?"}} = Server.task_get(asking["id"])

    assert {:ok, %{"events" => [event]}} = Server.task_changes(cursor: before)
    assert event["kind"] == "task.stopped"
    assert event["task_id"] == busy["id"]
    assert {:ok, %{"events" => all}} = Server.task_changes(cursor: start)
    assert length(all) == 9

    # The key is remembered too.
    {:ok, again} = Server.task_start("t", "quick", persona: "worker", idempotency_key: "k")
    assert again["id"] == done["id"]

    # A second restart adds nothing.
    {:ok, %{"cursor" => settled}} = Server.task_changes()
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})
    assert {:ok, %{"events" => []}} = Server.task_changes(cursor: settled)
  end

  test "a first job lost to a restart before it started is retried with a new key", %{
    opts: opts,
    tmp_dir: dir
  } do
    opts =
      [
        job_store: {Server.JobStore.File, path: Path.join(dir, "jobs")},
        store: {Server.Store.File, path: Path.join(dir, "agents.json")},
        max_concurrent: 1,
        job_ttl_ms: 0
      ] ++ opts

    start_supervised!({Server, opts})
    {:ok, _busy} = Server.task_start("t", "slow:30000", persona: "worker")
    {:ok, task} = Server.task_start("t", "do it", persona: "worker")
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    assert {:ok, %{"state" => "stopped"}} = Server.task_get(task["id"])
    send(Process.whereis(Server.Jobs), :sweep)
    Process.sleep(50)
    assert {:error, {:unknown_job, _}} = Server.get_job(task["job_id"])

    {:ok, %{"job_id" => next}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(next, 5_000)
    assert [_, key] = Regex.run(~r/report_key "([\w-]{24})"/, job["result"]["text"])
    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "r")
  end

  test "a task whose job the job store kept as lost says the server restarted", %{
    opts: opts,
    tmp_dir: dir
  } do
    opts = [job_store: {Server.JobStore.File, path: Path.join(dir, "jobs")}] ++ opts
    start_supervised!({Server, opts})
    {:ok, task} = Server.task_start("t", "slow:30000", persona: "worker")
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    assert {:ok, %{"state" => "stopped", "last_report" => "server restarted"}} =
             Server.task_get(task["id"])
  end

  test "a task waiting for input keeps its question when its job is kept as lost", %{
    opts: opts,
    tmp_dir: dir
  } do
    opts = [job_store: {Server.JobStore.File, path: Path.join(dir, "jobs")}] ++ opts
    start_supervised!({Server, opts})
    {:ok, task} = Server.task_start("t", "slow:30000", persona: "worker")
    {:ok, _} = Server.task_update(task["id"], state: "needs_input", question: "q?")
    :ok = stop_supervised(Server)
    start_supervised!({Server, opts})

    assert [%{"status" => "lost"}] = Server.list_jobs()

    assert {:ok, %{"state" => "needs_input", "question" => "q?"}} =
             Server.task_get(task["id"])
  end

  test "the database is private, in WAL mode and versioned", %{opts: opts, path: path} do
    start_supervised!({Server, opts})
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    :ok = stop_supervised(Server)

    {:ok, db} = Exqlite.Sqlite3.open(path)
    assert [["wal"]] = rows(db, "PRAGMA journal_mode")
    assert [[1]] = rows(db, "PRAGMA user_version")
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA user_version = 2")
    :ok = Exqlite.Sqlite3.close(db)

    assert {:error, {:task_store_schema_too_new, 2}} = Server.TaskStore.SQLite.init(path: path)
  end

  test "a directory or symlink is refused and keeps its permissions", %{tmp_dir: dir} do
    target = Path.join(dir, "other")
    File.write!(target, "")
    File.chmod!(target, 0o644)
    link = Path.join(dir, "link")
    File.ln_s!(target, link)
    folder = Path.join(dir, "folder")
    File.mkdir!(folder)
    File.chmod!(folder, 0o755)

    for path <- [link, folder] do
      assert {:error, :task_store_path_not_a_regular_file} =
               Server.TaskStore.SQLite.init(path: path)
    end

    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o644
    assert Bitwise.band(File.stat!(folder).mode, 0o777) == 0o755
  end

  defp rows(db, sql) do
    {:ok, statement} = Exqlite.Sqlite3.prepare(db, sql)
    {:ok, rows} = Exqlite.Sqlite3.fetch_all(db, statement)
    :ok = Exqlite.Sqlite3.release(db, statement)
    rows
  end
end

defmodule GenAgentServer.TasksDisabledTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  test "without a task store the tools say so and nothing else changes" do
    start_supervised!({Server, base: %{"backend" => "claude", "options" => %{}}})

    for result <- [
          Server.task_start("t", "p", persona: "x"),
          Server.task_get("task_x"),
          Server.task_list(),
          Server.task_update("task_x", report: "r"),
          Server.task_message("task_x", "hi"),
          Server.task_stop("task_x"),
          Server.task_close("task_x", "done"),
          Server.task_changes()
        ] do
      assert result == {:error, :tasks_disabled}
    end

    for auth <- [nil, %{role: :runner, subject: "r"}] do
      opts = if auth, do: [auth: auth], else: []
      {:ok, client} = Snodo.Client.direct(GenAgentServer.MCP.runtime(), opts)
      {:ok, result} = Snodo.Client.call_tool(client, "task_list", %{})
      assert result["isError"]
      assert hd(result["content"])["text"] =~ "tasks are not enabled"
    end

    assert Process.whereis(Module.concat(Server, Tasks)) == nil
  end
end
