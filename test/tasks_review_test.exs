defmodule GenAgentServer.TasksReview do
  @moduledoc false
  alias GenAgentServer, as: Server

  def opts(extra \\ []) do
    Keyword.merge(
      [
        backends: %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}},
        base: %{"backend" => "fake", "options" => %{}},
        personas: %{"worker" => %{"options" => %{}}},
        task_store: {Server.TaskStore.Memory, []}
      ],
      extra
    )
  end

  def clients do
    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    %{admin: admin, runner: runner}
  end

  def call(client, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(client, tool, args, timeout: 30_000)
    {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
  end

  def start!(prompt, opts \\ []) do
    {:ok, task} = Server.task_start("A title", prompt, [persona: "worker"] ++ opts)
    task
  end

  def finish!(task) do
    {:ok, _} = Server.await(task["job_id"], 5_000)
    {:ok, task} = Server.task_get(task["id"])
    task
  end

  def stop_all, do: for({n, _} <- GenAgent.list(), do: GenAgent.stop(n))
end

defmodule GenAgentServer.TasksAccessTest do
  use ExUnit.Case, async: false

  import GenAgentServer.TasksReview

  alias GenAgentServer, as: Server

  setup do
    stop_all()
    start_supervised!({Server, opts()})
    {:ok, clients()}
  end

  # Finding 1
  test "a runner learns nothing about a hidden task from the job tools", %{
    admin: admin,
    runner: runner
  } do
    hidden = finish!(start!("x"))
    seen = finish!(start!("y", runner_access: true))
    short = String.replace_prefix(hidden["id"], "task_", "")

    for view <- ["full", "summary"] do
      {false, %{"jobs" => jobs}} = call(runner, "job_list", %{"view" => view})
      assert Enum.map(jobs, & &1["id"]) == [seen["job_id"]]

      {false, %{"jobs" => [job]}} = call(runner, "job_list", %{"view" => view, "limit" => 1})
      assert job["id"] == seen["job_id"]
    end

    for tool <- ["job_get", "job_wait", "job_cancel"] do
      assert {true, message} = call(runner, tool, %{"job_id" => hidden["job_id"]})
      {true, missing} = call(runner, tool, %{"job_id" => "job_none"})
      assert message == String.replace(missing, "job_none", hidden["job_id"])
      refute message =~ short
    end

    for args <- [%{}, %{"agent" => hidden["agent"]}] do
      {false, usage} = call(runner, "usage", args)
      refute inspect(usage) =~ short
    end

    {false, usage} = call(runner, "usage", %{})
    assert Map.keys(usage["agents"]) == [seen["agent"]]
    assert usage["total"]["jobs"] == %{"completed" => 1}

    assert {false, %{"jobs" => [_, _]}} = call(admin, "job_list", %{})
    assert {false, _} = call(admin, "job_get", %{"job_id" => hidden["job_id"]})
    assert {false, %{"total" => total}} = call(admin, "usage", %{})
    assert total["jobs"] == %{"completed" => 2}
  end

  # Finding 1: a closed task is unreachable, and so are its jobs.
  test "closing a task does not expose its jobs to runners", %{runner: runner} do
    for access <- [false, true] do
      task = finish!(start!("x", runner_access: access))
      {:ok, _} = Server.task_close(task["id"], "done")
    end

    assert {false, %{"jobs" => []}} = call(runner, "job_list", %{})
    assert {false, usage} = call(runner, "usage", %{})
    assert usage["agents"] == %{}
  end

  # Finding 2
  test "a later agent with the same name is not the task's agent", %{runner: runner} do
    task = finish!(start!("x"))
    name = task["agent"]
    :ok = Server.delete_agent(name)
    {:ok, _} = Server.start_agent(name, persona: "worker", runner_access: true)

    for {tool, args} <- [{"task_get", %{}}, {"task_update", %{"report" => "mine"}}] do
      assert {true, message} = call(runner, tool, Map.put(args, "task_id", task["id"]))
      assert message =~ "unknown task"
    end

    assert {false, %{"tasks" => []}} = call(runner, "task_list", %{})
    assert {false, %{"jobs" => []}} = call(runner, "job_list", %{})

    assert {:error, {:unknown_agent, ^name}} = Server.task_message(task["id"], "again")
    assert [_] = Server.list_jobs()

    assert {:ok, %{"state" => "done"}} = Server.task_close(task["id"], "done")
    assert {:ok, %{"runner_access" => true}} = Server.get_agent(name)
  end

  # Finding 3
  test "input that is not plain data is refused and the tasks survive" do
    task = finish!(start!("x"))
    bad_utf8 = <<255>>

    bad_starts = [
      [options: %{x: self()}, idempotency_key: "k"],
      [options: %{x: {1, 2}}],
      [options: %{{1, 2} => 3}, idempotency_key: "k"],
      [options: %{x: [1 | 2]}, idempotency_key: "k"],
      [options: %{x: DateTime.utc_now()}, idempotency_key: "k"],
      [options: %{x: bad_utf8}, idempotency_key: "k"],
      [options: URI.parse("http://x")],
      [tags: ["a" | "b"]],
      [owner: self()]
    ]

    for extra <- bad_starts do
      assert {:error, {:invalid_task, _}} =
               Server.task_start("t", "p", [persona: "worker"] ++ extra)
    end

    bad_updates = [
      [options: ["a" | "b"]],
      [outputs: [%{label: "l", url: "u"} | 1]],
      [outputs: [%{{1} => "l"}]],
      [report: self()]
    ]

    for attrs <- bad_updates do
      assert {:error, {:invalid_task, _}} = Server.task_update(task["id"], attrs)
    end

    for result <- [
          Server.task_get(self()),
          Server.task_message(task["id"], "hi", from: self()),
          Server.task_stop(task["id"], reason: {1}),
          Server.task_close(task["id"], self()),
          Server.task_close(task["id"], "done", note: [1 | 2]),
          Server.task_list(tag: [1 | 2]),
          Server.task_changes(cursor: self())
        ] do
      assert {:error, {:invalid_task, _}} = result
    end

    assert {:ok, [%{"id" => id}]} = Server.task_list()
    assert id == task["id"]
    assert [_] = Server.list_agents()
  end

  # The key the worker reads in its first prompt (the fake agent echoes it).
  defp key(task) do
    {:ok, job} = Server.await(task["job_id"], 5_000)
    [_, key] = Regex.run(~r/report_key "([^"]+)"/, job["result"]["text"])
    key
  end

  # Finding 7
  test "a runner does not learn of a parent it cannot reach", %{runner: runner} do
    hidden = finish!(start!("x"))
    open = finish!(start!("y", runner_access: true))
    child = finish!(start!("z", runner_access: true, parent_id: hidden["id"]))
    other = finish!(start!("w", runner_access: true, parent_id: open["id"]))

    for {tool, args} <- [{"task_get", %{}}, {"task_update", %{"report" => "r"}}] do
      args = if tool == "task_update", do: Map.put(args, "report_key", key(child)), else: args
      {false, %{"task" => task}} = call(runner, tool, Map.put(args, "task_id", child["id"]))
      assert task["parent_id"] == nil
      refute inspect(task) =~ hidden["id"]

      args = if tool == "task_update", do: Map.put(args, "report_key", key(other)), else: args
      {false, %{"task" => task}} = call(runner, tool, Map.put(args, "task_id", other["id"]))
      assert task["parent_id"] == open["id"]
    end

    assert {:ok, %{"parent_id" => parent}} = Server.task_get(child["id"])
    assert parent == hidden["id"]
  end

  # Finding 8
  test "task_get shows a runner no more of a job than job_get", %{
    admin: admin,
    runner: runner
  } do
    task = finish!(start!("tool", runner_access: true))

    {false, %{"job" => job}} = call(runner, "job_get", %{"job_id" => task["job_id"]})

    {false, %{"task" => %{"job" => summary}}} =
      call(runner, "task_get", %{"task_id" => task["id"]})

    refute Map.has_key?(job, "progress")
    refute Map.has_key?(summary, "progress")
    assert summary["status"] == "completed"

    {false, %{"task" => %{"job" => full}}} = call(admin, "task_get", %{"task_id" => task["id"]})
    assert full["progress"]["tool_calls"] == 1
  end
end

defmodule GenAgentServer.TasksOutcomeTest do
  use ExUnit.Case, async: false

  import GenAgentServer.TasksReview

  alias GenAgentServer, as: Server

  setup do
    stop_all()
    start_supervised!({Server, opts(job_ttl_ms: 0)})
    :ok
  end

  # The task process is busy, so what happens next is queued behind it.
  defp busy do
    tasks = Process.whereis(Module.concat(Server, Tasks))
    :ok = :sys.suspend(tasks)
    tasks
  end

  # The job ends and is evicted before the task process hears of it.
  defp finish_and_evict(job_id) do
    {:ok, %{"status" => "completed"}} = Server.await(job_id, 5_000)
    send(Module.concat(Server, Jobs), :sweep)
    Server.capacity()
    {:error, {:unknown_job, _}} = Server.get_job(job_id)
  end

  defp queued(tasks) do
    case Process.info(tasks, :message_queue_len) do
      {_, 0} ->
        Process.sleep(5)
        queued(tasks)

      _ ->
        :ok
    end
  end

  defp kinds(id) do
    {:ok, task} = Server.task_get(id)
    {task, Enum.map(task["events"], & &1["kind"])}
  end

  # Finding 5
  test "an outcome is applied although its job was evicted first" do
    task = start!("slow:200")
    tasks = busy()
    finish_and_evict(task["job_id"])
    :ok = :sys.resume(tasks)

    {task, kinds} = kinds(task["id"])
    assert task["state"] == "ready_for_review"
    assert task["last_report"] =~ "slow:200"
    assert kinds == ~w(task.created task.working task.ready_for_review)
  end

  # Finding 6
  test "a new prompt does not lose the outcome of the job before it" do
    task = start!("slow:200")
    tasks = busy()
    message = Task.async(fn -> Server.task_message(task["id"], "slow:5000") end)
    queued(tasks)
    finish_and_evict(task["job_id"])
    :ok = :sys.resume(tasks)

    assert {:ok, %{"route" => "prompt"}} = Task.await(message)

    {task, kinds} = kinds(task["id"])
    assert task["state"] == "working"
    assert task["last_report"] =~ "slow:200"
    assert kinds == ~w(task.created task.working task.ready_for_review task.working)
  end
end

# Injects failures or waits at task-store writes.
defmodule GenAgentServer.CrashingTaskStore do
  @behaviour GenAgentServer.TaskStore

  alias GenAgentServer.TaskStore.SQLite

  @impl true
  def init(opts) do
    with {:ok, db} <- SQLite.init(opts),
         do: {:ok, {db, opts[:trip], opts[:at], opts}}
  end

  # :before_events - the write that reports the task as started never happens.
  # :first_write - the first write happens and nothing after it.
  # {:inject, fun} - as :before_events, running `fun` with the record first.
  # :fail_events - the first write with events returns an error.
  # :fail_after_first - every write but the first returns an error.
  # {:crash_when, fun} - the first matching write crashes before committing.
  # {:reject_when, fun} - matching writes return a store error.
  # {:before_write, fun} - waits or returns an error before a selected write.
  # {:after_write, fun} - runs after a successful write.
  @impl true

  # One clause per trip mode.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def commit({db, trip, at, _opts}, record, events) do
    cond do
      match?({:inject, _}, at) and events != [] and once?(trip) ->
        elem(at, 1).(record)
        raise "crash"

      match?({:crash_when, _}, at) and elem(at, 1).(record) and once?(trip) ->
        raise "crash"

      match?({:reject_when, _}, at) and elem(at, 1).(record, events) ->
        {:error, :disk}

      match?({:before_write, _}, at) ->
        with :ok <- elem(at, 1).(record, events), do: SQLite.commit(db, record, events)

      match?({:after_write, _}, at) ->
        with :ok <- SQLite.commit(db, record, events), do: elem(at, 1).(record, events)

      at == :fail_events and events != [] and once?(trip) ->
        {:error, :disk}

      at == :fail_after_first and not once?(trip) ->
        {:error, :disk}

      at == :before_events and events != [] and once?(trip) ->
        raise "crash"

      at == :first_write and once?(trip) ->
        :ok = SQLite.commit(db, record, events)
        raise "crash"

      true ->
        SQLite.commit(db, record, events)
    end
  end

  defp once?(trip), do: :atomics.add_get(trip, 1, 1) == 1

  @impl true
  def get({db, _, _, opts}, id) do
    with :ok <- before(opts[:before_read], id), do: SQLite.get(db, id)
  end

  @impl true
  def list({db, _, _, opts}, filters) do
    with :ok <- before(opts[:before_list], filters), do: SQLite.list(db, filters)
  end

  defp before(nil, _input), do: :ok
  defp before(hook, input), do: hook.(input)

  @impl true
  def events({db, _, _, _}, id, limit), do: SQLite.events(db, id, limit)
  @impl true
  def changes({db, _, _, _}, after_id, filters, limit),
    do: SQLite.changes(db, after_id, filters, limit)

  @impl true
  def snapshot({db, _, _, _}, filters, limit), do: SQLite.snapshot(db, filters, limit)
  @impl true
  def delete({db, _, _, _}, id), do: SQLite.delete(db, id)
  @impl true
  def close({db, _, _, _}), do: SQLite.close(db)
end

defmodule GenAgentServer.FailingAgentStore do
  @behaviour GenAgentServer.Store
  alias GenAgentServer.Store.File

  @impl true
  def init(opts) do
    with {:ok, path} <- File.init(opts), do: {:ok, {path, Keyword.fetch!(opts, :before_save)}}
  end

  @impl true
  def load({path, _before_save}), do: File.load(path)

  @impl true
  def save({path, before_save}, state) do
    with :ok <- before_save.(state), do: File.save(path, state)
  end
end

defmodule GenAgentServer.TasksCrashTest do
  use ExUnit.Case, async: false

  import GenAgentServer.TasksReview

  alias GenAgentServer, as: Server

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup do
    stop_all()
    :ok
  end

  defp boot(dir, at, extra \\ []) do
    {hooks, extra} = Keyword.split(extra, [:before_read, :before_list])

    store =
      {GenAgentServer.CrashingTaskStore,
       [path: Path.join(dir, "tasks.db"), trip: :atomics.new(1, []), at: at] ++ hooks}

    start_supervised!({Server, opts([task_store: store] ++ extra)})
  end

  defp crash_start(prompt) do
    catch_exit(Server.task_start("A title", prompt, persona: "worker", idempotency_key: "k"))
    restarted()
  end

  test "a bound report refuses an agent retired while settlement is saving", %{tmp_dir: dir} do
    owner = self()
    writes = :atomics.new(1, [])
    gate = make_ref()

    before_write = fn
      %{"state" => "ready_for_review"}, _events ->
        case :atomics.add_get(writes, 1, 1) do
          1 ->
            {:error, :disk}

          2 ->
            send(owner, {:settling, self(), gate})

            receive do
              {:resume_settlement, ^gate} -> :ok
            after
              5_000 -> {:error, :test_timeout}
            end

          _ ->
            :ok
        end

      _, _ ->
        :ok
    end

    boot(dir, {:before_write, before_write})
    %{"id" => id, "agent" => agent, "job_id" => job_id} = start!("original report")
    assert {:ok, %{"status" => "completed"}} = Server.await(job_id, 5_000)

    caller =
      Task.async(fn -> Server.task_update(id, session_agent: agent, report: "late report") end)

    assert_receive {:settling, tasks, ^gate}, 5_000

    try do
      assert :ok = Server.stop_agent(agent)
    after
      send(tasks, {:resume_settlement, gate})
    end

    assert {:error, {:unknown_task, ^id}} = Task.await(caller)
    assert {:ok, %{"last_report" => report, "events" => events}} = Server.task_get(id)
    assert report =~ "original report"
    assert Enum.map(events, & &1["kind"]) == ~w(task.created task.working task.ready_for_review)
  end

  defp restarted do
    case Server.task_list() do
      {:error, :tasks_disabled} ->
        Process.sleep(5)
        restarted()

      {:ok, _} ->
        :ok
    end
  end

  # Finding 4
  test "a retry after a crash finds the job that was already accepted", %{tmp_dir: dir} do
    boot(dir, :before_events)
    crash_start("slow:2000")

    task = start!("slow:2000", idempotency_key: "k")

    assert [%{"id" => job_id, "label" => label}] = Server.list_jobs()
    assert [_] = Server.list_agents()
    assert task["id"] == label
    assert task["job_id"] == job_id
    assert task["state"] == "working"
    assert {:ok, [_]} = Server.task_list()

    task = finish!(task)
    assert task["state"] == "ready_for_review"

    assert Enum.map(task["events"], & &1["kind"]) ==
             ~w(task.created task.working task.ready_for_review)
  end

  # Finding 4: nothing was accepted, so nothing is started by the retry.
  test "a start cut short before its job is stopped, not repeated", %{tmp_dir: dir} do
    boot(dir, :first_write)
    crash_start("p")

    task = start!("p", idempotency_key: "k")

    assert task["state"] == "stopped"
    assert task["last_report"] == "start interrupted"
    assert task["job_id"] == nil
    assert Server.list_jobs() == []
    assert Server.list_agents() == []

    assert {:ok, %{"events" => events}} = Server.task_get(task["id"])
    assert Enum.map(events, & &1["kind"]) == ~w(task.created task.stopped)
    assert {:ok, %{"state" => "done"}} = Server.task_close(task["id"], "done")
  end

  test "a crash before linking an accepted retry keeps the job that carries the new key", %{
    tmp_dir: dir
  } do
    armed = :atomics.new(1, [])
    crash? = fn task -> :atomics.get(armed, 1) == 1 and task["state"] == "working" end
    boot(dir, {:crash_when, crash?}, max_concurrent: 1)
    {task, busy} = stopped_before_first_turn()

    :atomics.put(armed, 1, 1)
    catch_exit(Server.task_message(task["id"], "retry"))
    restarted()

    assert [%{"id" => retry}] =
             Enum.filter(Server.list_jobs(agent: task["agent"]), &(&1["status"] == "queued"))

    assert {:ok, %{"job_id" => ^retry, "state" => "working"}} = Server.task_get(task["id"])

    {:ok, _} = Server.cancel(busy)
    assert {:ok, %{"result" => %{"text" => reply}}} = Server.await(retry, 5_000)
    assert [_, key] = Regex.run(~r/report_key "([\w-]{24})"/, reply)
    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "done")
    assert length(Server.list_jobs(agent: task["agent"])) == 2
  end

  test "a refused retry leaves the previous job linked and can be submitted again", %{
    tmp_dir: dir
  } do
    boot(dir, nil, max_concurrent: 1, max_pending: 1)
    {task, busy} = stopped_before_first_turn()
    previous = task["job_id"]
    {:ok, filler} = Server.submit("other", "queued")

    assert {:error, {:queue_full, 1}} = Server.task_message(task["id"], "retry")
    assert {:ok, %{"job_id" => ^previous, "state" => "stopped"}} = Server.task_get(task["id"])

    {:ok, _} = Server.cancel(filler)
    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")
    refute retry == previous

    {:ok, _} = Server.cancel(busy)
    assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)
  end

  test "closing a task keeps it closed when its accepted retry ends", %{tmp_dir: dir} do
    boot(dir, nil, max_concurrent: 1)
    {task, busy} = stopped_before_first_turn()

    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")
    assert {:ok, %{"state" => "done"}} = Server.task_close(task["id"], "done", note: "closed")
    assert {:ok, %{"status" => "cancelled"}} = Server.await(retry, 5_000)
    assert {:ok, %{"state" => "done", "close_note" => "closed"}} = Server.task_get(task["id"])
    {:ok, _} = Server.cancel(busy)
  end

  test "a follow-up uses a new job ID if the retry finishes while the manager is queried", %{
    tmp_dir: dir
  } do
    boot(dir, nil, max_concurrent: 1)
    {task, busy} = stopped_before_first_turn()
    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")

    manager = Process.whereis(Server.Manager)
    :ok = :sys.suspend(manager)

    followup =
      try do
        followup = Task.async(fn -> Server.task_message(task["id"], "follow up") end)

        wait_for(fn ->
          {:messages, calls} = Process.info(manager, :messages)
          Enum.any?(calls, &match?({:"$gen_call", _, {:incarnation, _}}, &1))
        end)

        {:ok, _} = Server.cancel(busy)
        assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)
        followup
      after
        :ok = :sys.resume(manager)
      end

    assert {:ok, %{"job_id" => next}} = Task.await(followup)
    refute next == retry
    assert {:ok, %{"status" => "completed", "prompt" => "retry"}} = Server.get_job(retry)
    assert {:ok, %{"status" => "completed", "prompt" => "follow up"}} = Server.await(next, 5_000)
  end

  test "recovery settles a retry evicted while its link is being saved", %{tmp_dir: dir} do
    test = self()
    steps = :atomics.new(3, [])

    before_write = fn task, _events ->
      case {:atomics.get(steps, 1), task["state"]} do
        {1, "working"} ->
          case :atomics.add_get(steps, 2, 1) do
            1 ->
              raise "crash"

            2 ->
              send(test, {:recovering_retry, self(), task["job_id"]})

              receive do
                :save_link -> :ok
              after
                5_000 -> raise "test did not release the retry link"
              end

            _ ->
              :ok
          end

        {1, "ready_for_review"} ->
          if :atomics.add_get(steps, 3, 1) == 1 do
            send(test, :rejected_linked_outcome)
            {:error, :disk}
          else
            :ok
          end

        _ ->
          :ok
      end
    end

    boot(dir, {:before_write, before_write}, max_concurrent: 1, job_ttl_ms: 0)
    {task, busy} = stopped_before_first_turn()
    :atomics.put(steps, 1, 1)
    catch_exit(Server.task_message(task["id"], "retry"))
    assert_receive {:recovering_retry, tasks, retry}, 1_000

    try do
      finish_and_sweep_retry(busy, retry)
    after
      send(tasks, :save_link)
    end

    assert_receive :rejected_linked_outcome, 1_000

    assert {:ok, %{"job_id" => ^retry, "state" => "ready_for_review", "last_report" => report}} =
             Server.task_get(task["id"])

    assert report =~ "retry"
  end

  test "a retry accepted after Tasks restarts updates the task list after a read failure", %{
    tmp_dir: dir
  } do
    test = self()
    fail_read = :atomics.new(1, [])

    boot(dir, nil,
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")},
      before_read: fn _id ->
        if :atomics.exchange(fail_read, 1, 0) == 1 do
          send(test, :failed_admission_read)
          {:error, :disk}
        else
          :ok
        end
      end
    )

    {task, busy} = stopped_before_first_turn()
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    retry =
      try do
        retry = restart_during_retry_admission(task["id"])
        assert {:ok, [%{"state" => "stopped"}]} = Server.task_list()
        :atomics.put(fail_read, 1, 1)
        retry
      after
        :ok = :sys.resume(writer)
      end

    assert_receive :failed_admission_read, 1_000

    jobs = Process.whereis(Server.Jobs)
    :ok = :sys.suspend(jobs)

    try do
      wait_for(
        fn ->
          {:messages, messages} = Process.info(jobs, :messages)

          Enum.any?(messages, fn
            {:"$gen_call", _, {:task_retry, ^retry, _}} -> true
            {:"$gen_cast", {:lookup_task_retry, ^retry, _, _, _}} -> true
            _ -> false
          end)
        end,
        400
      )

      reader = Task.async(fn -> {Server.task_list(), Server.task_changes()} end)

      assert {:ok, {{:ok, [%{"state" => "stopped"}]}, {:ok, %{"snapshot" => _}}}} =
               Task.yield(reader, 500)
    after
      :ok = :sys.resume(jobs)
    end

    wait_for(fn -> match?({:ok, [%{"state" => "working"}]}, Server.task_list()) end, 400)
    assert {:ok, %{"job_id" => ^retry}} = Server.task_get(task["id"])
    {:ok, _} = Server.cancel(busy)
    assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)
  end

  for {operation, state} <- [stop: "stopped", close: "done"] do
    test "#{operation} prevents dispatch of a retry with pending durable acceptance", %{
      tmp_dir: dir
    } do
      boot(dir, nil,
        max_concurrent: 1,
        job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
      )

      {task, busy} = stopped_before_first_turn()
      id = task["id"]
      writer = Process.whereis(Server.JobStore.Writer)
      :ok = :sys.suspend(writer)

      retry =
        try do
          retry = restart_during_retry_admission(id)

          result =
            case unquote(operation) do
              :stop -> Server.task_stop(id, reason: "stop before admission")
              :close -> Server.task_close(id, "done")
            end

          assert {:ok, %{"state" => unquote(state)}} = result
          retry
        after
          :ok = :sys.resume(writer)
        end

      assert {:ok, _} = Server.cancel(busy)
      assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.await(retry, 5_000)
      assert {:ok, %{"state" => unquote(state)}} = Server.task_get(id)
    end
  end

  test "recovery interrupts a closed task's running job while Manager is unavailable", %{
    tmp_dir: dir
  } do
    crash_after_close = fn
      %{"state" => "done"}, _events -> exit(:kill)
      _, _events -> :ok
    end

    boot(dir, {:after_write, crash_after_close})
    task = start!("slow:30000")
    job = task["job_id"]
    wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(job)) end)

    manager = Process.whereis(Server.Manager)
    :ok = :sys.suspend(manager)

    try do
      catch_exit(Server.task_close(task["id"], "done"))
      assert {:ok, result} = Server.await(job, 1_000)
      assert result["status"] == "interrupted"
    after
      :ok = :sys.resume(manager)
    end

    restarted()
    assert {:ok, %{"state" => "done"}} = Server.task_get(task["id"])
    agent = task["agent"]
    wait_for(fn -> Server.get_agent(agent) == {:error, {:unknown_agent, agent}} end)
  end

  test "close retires the agent while its held job's cancellation is still being saved", %{
    tmp_dir: dir
  } do
    boot(dir, nil,
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    assert {:ok, _} = Server.start_agent("busy", persona: "worker")
    assert {:ok, _} = Server.submit("busy", "slow:30000")
    task = start!("queued")
    job = task["job_id"]
    agent = task["agent"]
    assert {:ok, %{"status" => "queued"}} = Server.get_job(job)
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    try do
      close = Task.async(fn -> Server.task_close(task["id"], "done") end)
      assert {:ok, {:ok, %{"state" => "done"}}} = Task.yield(close, 1_000)
      assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
      assert Map.has_key?(:sys.get_state(Server.Jobs).settling, job)
    after
      :ok = :sys.resume(writer)
    end

    assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.await(job, 5_000)
  end

  for disposition <- [:resume, :restart] do
    test "close still retires the agent after a worker exit when Tasks must #{disposition}", %{
      tmp_dir: dir
    } do
      boot(dir, nil, job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")})
      task = start!("slow:30000")
      job = task["job_id"]
      agent = task["agent"]
      wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(job)) end)

      writer = Process.whereis(Server.JobStore.Writer)
      manager = Process.whereis(Server.Manager)
      :ok = :sys.suspend(writer)
      :ok = :sys.suspend(manager)
      close = Task.async(fn -> Server.task_close(task["id"], "done") end)

      try do
        try do
          wait_for(fn ->
            jobs = :sys.get_state(Server.Jobs)
            Map.has_key?(jobs.settling, job) and Map.has_key?(jobs.cancelling, job)
          end)

          [{worker, _}] = :sys.get_state(Server.Jobs).cancelling[job]
          tasks = Process.whereis(Server.Tasks)
          :ok = :sys.suspend(tasks)

          try do
            monitor = Process.monitor(worker)
            Process.exit(worker, :kill)
            assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
            assert Task.yield(close, 100) == nil
          after
            case unquote(disposition) do
              :resume -> :ok = :sys.resume(tasks)
              :restart -> Process.exit(tasks, :kill)
            end
          end
        after
          :ok = :sys.resume(writer)
        end

        if unquote(disposition) == :resume do
          assert {:ok, {:ok, %{"state" => "done"}}} = Task.yield(close, 1_000)
        end

        assert Map.has_key?(:sys.get_state(Server.Jobs).closing_agents, task["id"])
      after
        :ok = :sys.resume(manager)
      end

      if unquote(disposition) == :restart do
        assert {:ok, %{"state" => "done"}} = Task.await(close, 2_000)
      end

      wait_for(
        fn ->
          Server.get_agent(agent) == {:error, {:unknown_agent, agent}} and
            not Map.has_key?(:sys.get_state(Server.Jobs).closing_agents, task["id"])
        end,
        400
      )
    end
  end

  test "close sends its acknowledgement before Jobs drops the gate", %{tmp_dir: dir} do
    boot(dir, nil, job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")})
    task = start!("slow:30000")
    id = task["id"]
    job = task["job_id"]
    agent = task["agent"]
    wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(job)) end)

    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)
    close = Task.async(fn -> Server.task_close(id, "done") end)

    {worker, ack} =
      try do
        wait_for(fn ->
          jobs = :sys.get_state(Server.Jobs)
          Map.has_key?(jobs.settling, job) and Map.has_key?(jobs.cancelling, job)
        end)

        jobs = :sys.get_state(Server.Jobs)
        [{worker, _}] = jobs.cancelling[job]
        assert 1 = :erlang.trace(worker, true, [:send])
        {worker, jobs.closing_agents[id].ack}
      after
        :ok = :sys.resume(writer)
      end

    assert_receive {:trace, ^worker, :send, {:"$gen_call", _, {:agent_stop, ^agent, _}}, _},
                   1_000

    receive do
      {:trace, ^worker, :send, {:task_close_ack, ^ack}, _} ->
        :ok

      {:trace, ^worker, :send, {:"$gen_cast", {:finish_task_close, ^id, _}}, _} ->
        flunk("the worker released the gate before acknowledging the close")
    after
      1_000 -> flunk("the worker did not acknowledge the close")
    end

    assert_receive {:trace, ^worker, :send, {:"$gen_cast", {:finish_task_close, ^id, _}}, _},
                   1_000

    assert {:ok, %{"state" => "done"}} = Task.await(close, 1_000)
  end

  test "a close can return after retirement while Tasks is stalled", %{tmp_dir: dir} do
    boot(dir, nil)
    task = finish!(start!("first"))
    agent = task["agent"]
    manager = Process.whereis(Server.Manager)
    :ok = :sys.suspend(manager)
    close = Task.async(fn -> Server.task_close(task["id"], "done") end)

    tasks =
      try do
        wait_for(fn ->
          {:messages, messages} = Process.info(manager, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:agent_stop, ^agent, _}}, &1))
        end)

        tasks = Process.whereis(Server.Tasks)
        :ok = :sys.suspend(tasks)
        tasks
      after
        :ok = :sys.resume(manager)
      end

    try do
      assert {:ok, %{"state" => "done"}} = Task.await(close, 1_000)
      assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
      wait_for(fn -> not Map.has_key?(:sys.get_state(Server.Jobs).closing_agents, task["id"]) end)
    after
      :ok = :sys.resume(tasks)
    end
  end

  test "a new close leaves recovery free to interrupt other jobs while Manager is stalled", %{
    tmp_dir: dir
  } do
    test = self()
    restarting = :atomics.new(1, [])

    boot(dir, nil,
      max_concurrent: 2,
      before_list: fn filters ->
        if filters == %{open: true} and :atomics.compare_exchange(restarting, 1, 1, 0) == :ok do
          send(test, {:recovering, self()})

          receive do
            :continue_recovery -> :ok
          after
            2_000 -> {:error, :test_timeout}
          end
        else
          :ok
        end
      end
    )

    fresh = finish!(start!("fresh"))
    tasks = [start!("slow:30000"), start!("slow:30000")]

    later =
      for %{"job_id" => job, "agent" => agent} <- tasks do
        wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(job)) end)
        assert {:ok, later} = Server.submit(agent, "queued after close")
        later
      end

    tasks_pid = Process.whereis(Server.Tasks)
    jobs = Process.whereis(Server.Jobs)

    # Seed two committed closes whose retirement is still pending.
    :sys.replace_state(tasks_pid, fn s ->
      for %{"id" => id, "agent" => agent, "job_id" => job} <- tasks do
        assert {:ok, row} = s.mod.get(s.ref, id)
        assert :ok = Server.Jobs.hold_task_close(jobs, id, agent, row["incarnation"], make_ref())

        closed = %{
          row
          | "state" => "done",
            "outcome" => "done",
            "closed_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "settled_job" => job
        }

        assert :ok = s.mod.commit(s.ref, closed, [])
      end

      s
    end)

    manager = Process.whereis(Server.Manager)
    :ok = :sys.suspend(manager)

    close =
      try do
        :atomics.put(restarting, 1, 1)
        Process.exit(tasks_pid, :kill)
        assert_receive {:recovering, recovered}, 1_000
        fresh_id = fresh["id"]
        close = Task.async(fn -> Server.task_close(fresh_id, "done") end)

        wait_for(fn ->
          {:messages, messages} = Process.info(recovered, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:close, ^fresh_id, "done", nil, _}}, &1))
        end)

        send(recovered, :continue_recovery)

        for %{"job_id" => job} <- tasks do
          assert {:ok, result} = Server.await(job, 2_000)
          assert result["status"] == "interrupted"
        end

        wait_for(fn ->
          {:messages, messages} = Process.info(manager, :messages)

          Enum.all?(tasks, fn %{"agent" => agent} ->
            Enum.any?(messages, &match?({:"$gen_call", _, {:agent_stop, ^agent, _}}, &1))
          end)
        end)

        gates = :sys.get_state(jobs).closing_agents
        for %{"id" => id} <- tasks, do: assert(Map.has_key?(gates, id))

        for job <- later do
          assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(job)
        end

        assert Task.yield(close, 0) == nil
        close
      after
        :ok = :sys.resume(manager)
      end

    assert {:ok, %{"state" => "done"}} = Task.await(close, 1_000)

    for %{"agent" => agent} <- tasks do
      wait_for(fn -> Server.get_agent(agent) == {:error, {:unknown_agent, agent}} end)
    end

    for job <- later do
      assert {:ok, %{"status" => "failed", "started_at" => nil}} = Server.await(job, 5_000)
    end
  end

  for admission <- [:accepted, :refused, :refused_before_close] do
    test "a close holds the agent when retry admission is #{admission}", %{
      tmp_dir: dir
    } do
      boot(dir, nil,
        max_concurrent: 1,
        job_store_timeout_ms: 3_000,
        job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
      )

      {task, busy} = stopped_before_first_turn()
      agent = task["agent"]
      assert {:ok, already_queued} = Server.submit(agent, "queued before close")
      writer = Process.whereis(Server.JobStore.Writer)
      manager = Process.whereis(Server.Manager)
      :ok = :sys.suspend(writer)

      {retry, close} =
        try do
          retry = restart_during_retry_admission(task["id"])

          if unquote(admission) == :refused_before_close do
            wait_for(
              fn -> not Map.has_key?(:sys.get_state(Server.Jobs).accepting, retry) end,
              800
            )
          end

          :ok = :sys.suspend(manager)
          close = Task.async(fn -> Server.task_close(task["id"], "done") end)
          {retry, close}
        catch
          kind, reason ->
            :sys.resume(writer)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      later =
        try do
          cancel =
            try do
              wait_for(fn ->
                {:messages, messages} = Process.info(manager, :messages)
                Enum.any?(messages, &match?({:"$gen_call", _, {:agent_stop, ^agent, _}}, &1))
              end)

              cancel = Task.async(fn -> Server.cancel(busy) end)
              wait_for(fn -> Map.has_key?(:sys.get_state(Server.Jobs).settling, busy) end)

              if unquote(admission) != :refused_before_close do
                assert Map.has_key?(:sys.get_state(Server.Jobs).accepting, retry)
              end

              assert {:ok, %{"status" => "queued"}} = Server.get_job(already_queued)

              if unquote(admission) == :refused do
                wait_for(
                  fn -> not Map.has_key?(:sys.get_state(Server.Jobs).accepting, retry) end,
                  800
                )

                assert {:error, {:unknown_job, ^retry}} = Server.get_job(retry)
                assert %{"queued" => 1} = Server.capacity()
              end

              cancel
            after
              :ok = :sys.resume(writer)
            end

          assert {:ok, _} = Task.await(cancel)
          assert {:ok, later} = Server.submit(agent, "later")
          assert {:ok, _} = Server.JobStore.Writer.load(Server.JobStore.Writer)
          Server.capacity()

          assert {:ok, %{"status" => "queued", "started_at" => nil}} =
                   Server.get_job(already_queued)

          assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(later)
          later
        after
          :ok = :sys.resume(manager)
        end

      assert {:ok, %{"state" => "done"}} = Task.await(close)

      assert {:ok, %{"status" => "failed", "started_at" => nil}} =
               Server.await(already_queued, 5_000)

      assert {:ok, %{"status" => "failed", "started_at" => nil}} = Server.await(later, 5_000)

      if unquote(admission) == :accepted do
        assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.await(retry, 5_000)
      end
    end
  end

  test "an accepted retry waits for a pending stop write and runs if the write fails", %{
    tmp_dir: dir
  } do
    test = self()

    before_write = fn
      %{"last_report" => "stop before admission"}, _ ->
        send(test, {:stopping_retry, self()})

        receive do
          :fail_stop -> {:error, :disk}
        after
          5_000 -> raise "test did not release the stop write"
        end

      _, _ ->
        :ok
    end

    boot(dir, {:before_write, before_write},
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, busy} = stopped_before_first_turn()
    id = task["id"]
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    {retry, caller, tasks} =
      try do
        retry = restart_during_retry_admission(id)
        caller = Task.async(fn -> Server.task_stop(id, reason: "stop before admission") end)
        assert_receive {:stopping_retry, tasks}, 1_000
        {retry, caller, tasks}
      after
        :ok = :sys.resume(writer)
      end

    later =
      try do
        assert {:ok, _} = Server.cancel(busy)
        assert {:ok, later} = Server.submit(task["agent"], "after retry")
        assert {:ok, _} = Server.JobStore.Writer.load(Server.JobStore.Writer)
        Server.capacity()
        assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(retry)
        assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(later)
        later
      after
        send(tasks, :fail_stop)
      end

    assert {:error, {:task_store_failed, :disk}} = Task.await(caller)
    assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)

    assert {:ok, %{"status" => "completed", "result" => %{"text" => text}}} =
             Server.await(later, 5_000)

    assert text =~ "first=retry"
    assert {:ok, %{"job_id" => ^retry, "state" => "ready_for_review"}} = Server.task_get(id)
  end

  test "a published retry never starts while its cancellation is being written", %{tmp_dir: dir} do
    test = self()

    before_write = fn
      %{"last_report" => "stop before admission"}, _ ->
        send(test, {:stopping_retry, self()})

        receive do
          :save_stop -> :ok
        after
          5_000 -> raise "test did not release the stop write"
        end

      _, _ ->
        :ok
    end

    boot(dir, {:before_write, before_write},
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, busy} = stopped_before_first_turn()
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    {retry, caller, tasks} =
      try do
        retry = restart_during_retry_admission(task["id"])

        caller =
          Task.async(fn -> Server.task_stop(task["id"], reason: "stop before admission") end)

        assert_receive {:stopping_retry, tasks}, 1_000
        {retry, caller, tasks}
      after
        :ok = :sys.resume(writer)
      end

    assert {:ok, _} = Server.cancel(busy)
    assert {:ok, _} = Server.JobStore.Writer.load(Server.JobStore.Writer)
    assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(retry)
    :ok = :sys.suspend(writer)

    try do
      send(tasks, :save_stop)
      assert {:ok, %{"state" => "stopped"}} = Task.await(caller)
      Server.capacity()
      assert {:ok, %{"started_at" => nil}} = Server.get_job(retry)
    after
      :ok = :sys.resume(writer)
    end

    assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.await(retry, 5_000)
  end

  for {phase, operation, outcome} <- [
        {:before_write, :stop, "completed"},
        {:after_write, :stop, "cancelled"},
        {:after_write, :close, "cancelled"}
      ] do
    test "a Tasks crash #{phase} resolves the retry hold from the saved #{operation}", %{
      tmp_dir: dir
    } do
      crash_at_stop = fn
        %{"last_report" => "stop before admission"}, _ -> raise "crash at stop"
        %{"state" => "done"}, _ -> raise "crash at close"
        _, _ -> :ok
      end

      boot(dir, {unquote(phase), crash_at_stop},
        max_concurrent: 1,
        job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
      )

      {task, busy} = stopped_before_first_turn()
      writer = Process.whereis(Server.JobStore.Writer)
      :ok = :sys.suspend(writer)

      retry =
        try do
          retry = restart_during_retry_admission(task["id"])

          case unquote(operation) do
            :stop -> catch_exit(Server.task_stop(task["id"], reason: "stop before admission"))
            :close -> catch_exit(Server.task_close(task["id"], "done"))
          end

          restarted()
          retry
        after
          :ok = :sys.resume(writer)
        end

      assert {:ok, _} = Server.cancel(busy)
      assert {:ok, %{"status" => unquote(outcome)}} = Server.await(retry, 5_000)

      if unquote(operation) == :close do
        agent = task["agent"]
        wait_for(fn -> Server.get_agent(agent) == {:error, {:unknown_agent, agent}} end)
      end
    end
  end

  for {phase, state, status, final_state} <- [
        {:after_write, "done", "cancelled", "done"},
        {:before_write, "done", "completed", "ready_for_review"},
        {:after_write, "stopped", "cancelled", "stopped"}
      ] do
    test "a Tasks crash #{phase} preserves the ordinary queue decision for #{state}", %{
      tmp_dir: dir
    } do
      test = self()

      pause = fn
        %{"state" => unquote(state)}, _events ->
          send(test, {:writing_terminal_state, self()})

          receive do
            :interrupt_write -> exit(:kill)
          after
            2_000 -> exit(:terminal_write_test_timeout)
          end

        _, _events ->
          :ok
      end

      boot(dir, {unquote(phase), pause}, max_concurrent: 1)
      assert {:ok, _} = Server.start_agent("other", persona: "worker")
      assert {:ok, busy} = Server.submit("other", "slow:30000")
      task = start!("queued")
      id = task["id"]
      job = task["job_id"]
      assert {:ok, %{"status" => "queued"}} = Server.get_job(job)

      writer =
        Task.async(fn ->
          case unquote(state) do
            "done" -> catch_exit(Server.task_close(id, "done"))
            "stopped" -> catch_exit(Server.task_stop(id))
          end
        end)

      assert_receive {:writing_terminal_state, tasks}, 1_000

      try do
        assert {:ok, _} = Server.cancel(busy)
        Server.capacity()
        assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(job)
      after
        send(tasks, :interrupt_write)
      end

      Task.await(writer)
      restarted()
      assert {:ok, %{"status" => unquote(status)} = result} = Server.await(job, 5_000)
      assert is_nil(result["started_at"]) == (unquote(status) == "cancelled")
      assert {:ok, %{"state" => unquote(final_state)}} = Server.task_get(id)
    end
  end

  test "a resumed task never dispatches its older held job after another settlement", %{
    tmp_dir: dir
  } do
    test = self()
    phase = :atomics.new(1, [])

    crash_after_stop = fn
      %{"last_report" => "original stop"}, _events ->
        if :atomics.compare_exchange(phase, 1, 0, 1) == :ok, do: exit(:kill), else: :ok

      _, _events ->
        :ok
    end

    boot(dir, {:after_write, crash_after_stop},
      max_concurrent: 1,
      before_read: fn _id ->
        if :atomics.compare_exchange(phase, 1, 1, 2) == :ok do
          send(test, :failed_hold_recovery_read)
          {:error, :disk}
        else
          :ok
        end
      end
    )

    assert {:ok, _} = Server.start_agent("other", persona: "worker")
    assert {:ok, busy} = Server.submit("other", "slow:30000")
    task = start!("first")
    id = task["id"]
    original = task["job_id"]
    catch_exit(Server.task_stop(id, reason: "original stop"))
    restarted()
    assert_receive :failed_hold_recovery_read, 1_000

    assert {:ok, %{"route" => "prompt", "job_id" => later}} = Server.task_message(id, "again")
    assert {:ok, _} = Server.cancel(later)
    assert {:ok, %{"job_id" => ^later, "state" => "stopped"}} = Server.task_get(id)
    assert {:ok, %{"status" => "queued"}} = Server.get_job(original)

    assert {:ok, _} = Server.cancel(busy)
    assert {:ok, completed} = Server.await(original, 5_000)
    assert completed["status"] == "cancelled"
    assert is_nil(completed["started_at"])
  end

  test "a close holds later jobs until the agent retires even if its current job is cancelled",
       %{tmp_dir: dir} do
    boot(dir, nil, max_concurrent: 2, max_pending: 2, job_ttl_ms: 0)
    assert {:ok, _} = Server.start_agent("first-slot", persona: "worker")
    assert {:ok, _} = Server.start_agent("second-slot", persona: "worker")
    assert {:ok, first} = Server.submit("first-slot", "slow:30000")
    assert {:ok, second} = Server.submit("second-slot", "slow:30000")
    task = start!("queued")
    agent = task["agent"]
    original = task["job_id"]
    assert {:ok, later} = Server.submit(agent, "later")
    assert {:ok, %{"status" => "queued"}} = Server.get_job(original)
    manager = Process.whereis(Server.Manager)
    :ok = :sys.suspend(manager)

    close = Task.async(fn -> Server.task_close(task["id"], "done") end)

    try do
      wait_for(fn ->
        {:messages, messages} = Process.info(manager, :messages)
        Enum.any?(messages, &match?({:"$gen_call", _, {:agent_stop, ^agent, _}}, &1))
      end)

      assert {:ok, _} = Server.cancel(first)
      Server.capacity()
      assert {:ok, %{"status" => "queued"}} = Server.get_job(later)

      assert {:ok, _} = Server.cancel(original)
      assert %{"queued" => 1} = Server.capacity()
      send(Server.Jobs, :sweep)
      assert %{"queued" => 1} = Server.capacity()
      assert {:error, {:unknown_job, ^original}} = Server.get_job(original)

      assert {:ok, unrelated} = Server.submit("first-slot", "unrelated")
      assert {:ok, %{"status" => "completed"}} = Server.await(unrelated, 5_000)
      assert {:ok, _} = Server.cancel(second)
      Server.capacity()
      assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(later)
    after
      :ok = :sys.resume(manager)
    end

    assert {:ok, %{"state" => "done"}} = Task.await(close)
    assert {:ok, result} = Server.await(later, 5_000)
    assert result["status"] == "failed"
    assert is_nil(result["started_at"])
  end

  test "releasing a hold cannot dispatch a job whose cancellation is still being written", %{
    tmp_dir: dir
  } do
    test = self()

    pause_close = fn
      %{"state" => "done"}, _events ->
        send(test, {:writing_close, self()})

        receive do
          :refuse_close -> {:error, :disk}
        after
          2_000 -> exit(:close_write_test_timeout)
        end

      _, _events ->
        :ok
    end

    boot(dir, {:before_write, pause_close},
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    assert {:ok, _} = Server.start_agent("other", persona: "worker")
    assert {:ok, busy} = Server.submit("other", "slow:30000")
    task = start!("queued")
    job = task["job_id"]
    close = Task.async(fn -> Server.task_close(task["id"], "done") end)
    assert_receive {:writing_close, tasks}, 1_000
    assert {:ok, _} = Server.cancel(busy)
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    cancel = Task.async(fn -> Server.cancel(job) end)

    try do
      wait_for(fn -> Map.has_key?(:sys.get_state(Server.Jobs).settling, job) end)
      send(tasks, :refuse_close)
      assert {:error, {:task_store_failed, :disk}} = Task.await(close)
      refute Map.has_key?(:sys.get_state(Server.Jobs).inflight, job)
    after
      :ok = :sys.resume(writer)
    end

    assert {:ok, result} = Task.await(cancel)
    assert result["status"] == "cancelled"
    assert is_nil(result["started_at"])
  end

  test "a failed close leaves an ordinary job in front of later jobs for its agent", %{
    tmp_dir: dir
  } do
    test = self()

    pause = fn
      %{"state" => "done"}, _events ->
        send(test, {:writing_close, self()})

        receive do
          :refuse_close -> {:error, :disk}
        after
          2_000 -> exit(:close_write_test_timeout)
        end

      _, _events ->
        :ok
    end

    boot(dir, {:before_write, pause}, max_concurrent: 1)
    assert {:ok, _} = Server.start_agent("other", persona: "worker")
    assert {:ok, busy} = Server.submit("other", "slow:30000")
    task = start!("slow:30000")
    original = task["job_id"]
    assert {:ok, later} = Server.submit(task["agent"], "later")
    close = Task.async(fn -> Server.task_close(task["id"], "done") end)
    assert_receive {:writing_close, tasks}, 1_000

    try do
      assert {:ok, _} = Server.cancel(busy)
      Server.capacity()
      assert {:ok, %{"status" => "queued"}} = Server.get_job(original)
      assert {:ok, %{"status" => "queued"}} = Server.get_job(later)
    after
      send(tasks, :refuse_close)
    end

    assert {:error, {:task_store_failed, :disk}} = Task.await(close)
    wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(original)) end)
    assert {:ok, %{"status" => "queued"}} = Server.get_job(later)
  end

  test "recovery preserves worker input when a linked retry becomes lost", %{tmp_dir: dir} do
    boot(dir, nil,
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, busy} = stopped_before_first_turn()
    id = task["id"]
    assert {:ok, %{"job_id" => retry}} = Server.task_message(id, "slow:30000")
    assert {:ok, _} = Server.cancel(busy)

    wait_for(fn ->
      match?({:ok, %{"started_at" => at}} when is_binary(at), Server.get_job(retry))
    end)

    assert {:ok, _} =
             Server.task_update(id,
               state: "needs_input",
               question: "Which route?",
               options: ["left", "right"],
               report: "reached the fork"
             )

    Server.capacity()
    assert {:ok, _} = Server.JobStore.Writer.load(Server.JobStore.Writer)
    tasks = Process.whereis(Server.Tasks)
    monitor = Process.monitor(tasks)
    Process.exit(Process.whereis(Server.Jobs), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, _}, 1_000
    restarted()

    assert {:ok, %{"status" => "lost", "started_at" => at}} = Server.get_job(retry)
    assert is_binary(at)

    assert {:ok,
            %{
              "state" => "needs_input",
              "question" => "Which route?",
              "options" => ["left", "right"],
              "last_report" => "reached the fork"
            }} = Server.task_get(id)
  end

  test "startup retries a failed abandonment before any individual task read", %{tmp_dir: dir} do
    test = self()
    fail_write = :atomics.new(1, [])

    reject = fn task, _events ->
      if task["last_report"] == "server restarted" and :atomics.exchange(fail_write, 1, 0) == 1 do
        send(test, :failed_abandonment)
        true
      else
        false
      end
    end

    boot(dir, {:reject_when, reject}, max_concurrent: 1)
    {task, _busy} = stopped_before_first_turn()

    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")

    :atomics.put(fail_write, 1, 1)
    tasks = Process.whereis(Server.Tasks)
    monitor = Process.monitor(tasks)
    Process.exit(Process.whereis(Server.Jobs), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, _}, 1_000
    restarted()
    assert_receive :failed_abandonment, 1_000

    wait_for(fn -> match?({:ok, [%{"state" => "stopped"}]}, Server.task_list()) end, 400)
    assert {:ok, %{"snapshot" => %{"tasks" => [%{"state" => "stopped"}]}}} = Server.task_changes()

    assert {:ok, %{"job_id" => follow_up}} = Server.task_message(task["id"], "follow up")
    refute follow_up == retry
  end

  test "delayed recovery settles the previous job when a reserved retry was never submitted", %{
    tmp_dir: dir
  } do
    test = self()
    phase = :atomics.new(1, [])

    reject = fn task, _events ->
      case {task["state"], :atomics.get(phase, 1)} do
        {"stopped", 1} ->
          send(test, :rejected_settlement)
          true

        {state, 2} when state in ["working", "stopped"] ->
          :atomics.put(phase, 1, 3)
          send(test, :rejected_abandonment)
          true

        {"stopped", 3} ->
          send(test, :rejected_retry_settlement)
          true

        _ ->
          false
      end
    end

    boot(dir, {:reject_when, reject}, max_concurrent: 1, job_ttl_ms: 0)
    assert {:ok, _} = Server.start_agent("other", persona: "worker")
    assert {:ok, _} = Server.submit("other", "slow:30000")
    task = start!("first")
    :atomics.put(phase, 1, 1)
    assert {:ok, _} = Server.cancel(task["job_id"])
    assert_receive :rejected_settlement, 1_000
    assert :ok = Supervisor.terminate_child(Server, Server.Tasks)

    # A task survives a crash after persisting the retry ID but before submitting it.
    {:ok, db} = Server.TaskStore.SQLite.init(path: Path.join(dir, "tasks.db"))
    assert {:ok, %{"state" => "working"} = record} = Server.TaskStore.SQLite.get(db, task["id"])
    record = Map.put(record, "pending_retry_job", Server.Jobs.new_id())
    assert :ok = Server.TaskStore.SQLite.commit(db, record, [])
    Server.TaskStore.SQLite.close(db)

    :atomics.put(phase, 1, 2)
    assert {:ok, _} = Supervisor.restart_child(Server, Server.Tasks)
    assert_receive :rejected_abandonment, 1_000
    assert_receive :rejected_retry_settlement, 2_000

    send(Server.Jobs, :sweep)
    Server.capacity()
    assert {:error, {:unknown_job, _}} = Server.get_job(task["job_id"])
    :atomics.put(phase, 1, 4)

    wait_for(fn -> match?({:ok, [%{"state" => "stopped"}]}, Server.task_list()) end, 600)
    assert {:ok, %{"snapshot" => %{"tasks" => [%{"state" => "stopped"}]}}} = Server.task_changes()
    assert {:ok, %{"last_report" => "job cancelled: cancelled"}} = Server.task_get(task["id"])
  end

  test "an evicted retry stays pending until its link and result are saved together", %{
    tmp_dir: dir
  } do
    test = self()
    failing = :atomics.new(1, [])
    read_failure = :atomics.new(1, [])

    reject = fn task, events ->
      if task["state"] == "ready_for_review" do
        send(test, {:saving_outcome, Enum.map(events, & &1["kind"])})
        :atomics.get(failing, 1) == 1
      else
        false
      end
    end

    boot(dir, {:reject_when, reject},
      max_concurrent: 1,
      job_ttl_ms: 0,
      before_read: fn _id ->
        if :atomics.exchange(read_failure, 1, 0) == 1 do
          send(test, :rejected_retry_read)
          {:error, :disk}
        else
          :ok
        end
      end,
      before_list: fn
        %{idempotency_key: "repeated"} -> :atomics.put(failing, 1, 0)
        _ -> :ok
      end,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, busy} = stopped_before_first_turn(idempotency_key: "repeated")
    :atomics.put(failing, 1, 1)
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    {tasks, retry, read} =
      try do
        retry = restart_during_retry_admission(task["id"])
        tasks = Process.whereis(Server.Tasks)
        :ok = :sys.suspend(tasks)
        {tasks, retry, :gen_server.send_request(tasks, {:get, task["id"], :admin})}
      after
        :ok = :sys.resume(writer)
      end

    try do
      finish_and_sweep_retry(busy, retry)
    after
      :ok = :sys.resume(tasks)
    end

    assert {:reply, {:error, {:task_store_failed, :disk}}} =
             :gen_server.wait_response(read, 1_000)

    assert_receive {:saving_outcome, ["task.working", "task.ready_for_review"]}

    wait_for(fn -> Map.has_key?(:sys.get_state(tasks).retry_outcomes, retry) end)
    :atomics.put(read_failure, 1, 1)
    send(tasks, {:retry_finished_job, retry})
    assert_receive :rejected_retry_read, 1_000
    state = :sys.get_state(tasks)
    %{outcome: {saved, _code}} = state.retry_outcomes[retry]
    assert saved["result"]["text"] =~ ~s(report_key "[redacted]")
    original_job = task["job_id"]

    assert {:ok, %{"job_id" => ^original_job, "pending_retry_job" => ^retry}} =
             state.mod.get(state.ref, task["id"])

    jobs = Process.whereis(Server.Jobs)
    :ok = :sys.suspend(jobs)

    try do
      reader = Task.async(fn -> start!("first", idempotency_key: "repeated") end)

      assert {:ok, %{"job_id" => ^retry, "state" => "ready_for_review"}} =
               Task.yield(reader, 500)
    after
      :ok = :sys.resume(jobs)
    end
  end

  test "a linked retry uses the published job while Jobs is suspended", %{tmp_dir: dir} do
    boot(dir, nil, max_concurrent: 1)
    {task, _busy} = stopped_before_first_turn()
    id = task["id"]
    assert {:ok, %{"job_id" => retry}} = Server.task_message(id, "retry")
    jobs = Process.whereis(Server.Jobs)
    :ok = :sys.suspend(jobs)

    try do
      reader =
        Task.async(fn ->
          assert {:ok, %{"job_id" => ^retry}} = Server.task_get(id)

          assert {:ok, %{"last_report" => "progress"}} =
                   Server.task_update(id, report: "progress")

          assert {:ok, [_]} = Server.task_list()
        end)

      assert {:ok, _} = Task.yield(reader, 500)
    after
      :ok = :sys.resume(jobs)
    end
  end

  test "a repeated task start does not wait on an unlinked retry", %{tmp_dir: dir} do
    boot(dir, nil,
      max_concurrent: 1,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, _busy} = stopped_before_first_turn(idempotency_key: "repeated")
    id = task["id"]
    writer = Process.whereis(Server.JobStore.Writer)
    jobs = Process.whereis(Server.Jobs)
    :ok = :sys.suspend(writer)

    try do
      restart_during_retry_admission(id)
      :ok = :sys.suspend(jobs)

      try do
        reader = Task.async(fn -> start!("first", idempotency_key: "repeated") end)
        assert {:ok, %{"id" => ^id, "state" => "stopped"}} = Task.yield(reader, 500)
      after
        :ok = :sys.resume(jobs)
      end
    after
      :ok = :sys.resume(writer)
    end
  end

  test "a repeated task start reads an already published retry outcome", %{tmp_dir: dir} do
    boot(dir, nil, max_concurrent: 1)
    {task, busy} = stopped_before_first_turn(idempotency_key: "repeated")
    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")
    tasks = Process.whereis(Server.Tasks)
    :ok = :sys.suspend(tasks)

    reader =
      try do
        reader = Task.async(fn -> start!("first", idempotency_key: "repeated") end)

        wait_for(fn ->
          {:messages, messages} = Process.info(tasks, :messages)
          Enum.any?(messages, &match?({:"$gen_call", _, {:start, _}}, &1))
        end)

        assert {:ok, _} = Server.cancel(busy)
        assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)
        reader
      after
        :ok = :sys.resume(tasks)
      end

    assert %{"job_id" => ^retry, "state" => "ready_for_review", "last_report" => report} =
             Task.await(reader)

    assert report =~ "retry"
  end

  test "a completion survives the first task read failing after the retry was evicted", %{
    tmp_dir: dir
  } do
    test = self()
    fail_read = :atomics.new(1, [])

    boot(dir, nil,
      max_concurrent: 1,
      job_ttl_ms: 0,
      before_read: fn _id ->
        if :atomics.exchange(fail_read, 1, 0) == 1 do
          send(test, :initial_retry_read_failed)
          {:error, :disk}
        else
          :ok
        end
      end
    )

    {task, busy} = stopped_before_first_turn()
    assert {:ok, %{"job_id" => retry}} = Server.task_message(task["id"], "retry")
    assert {:ok, [%{"state" => "working"}]} = Server.task_list()
    tasks = Process.whereis(Server.Tasks)
    :ok = :sys.suspend(tasks)

    try do
      finish_and_sweep_retry(busy, retry)
      :atomics.put(fail_read, 1, 1)
    after
      :ok = :sys.resume(tasks)
    end

    assert_receive :initial_retry_read_failed, 1_000

    assert {:ok, %{"job_id" => ^retry, "state" => "ready_for_review", "last_report" => report}} =
             Server.task_get(task["id"])

    assert report =~ ~s(report_key "[redacted]")
  end

  test "a retry finished before submission returns is linked and settled together", %{
    tmp_dir: dir
  } do
    test = self()

    observe = fn task, events ->
      if task["state"] == "ready_for_review",
        do: send(test, {:retry_events, Enum.map(events, & &1["kind"])})

      false
    end

    boot(dir, {:reject_when, observe},
      max_concurrent: 1,
      job_ttl_ms: 0,
      job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    )

    {task, busy} = stopped_before_first_turn()
    writer = Process.whereis(Server.JobStore.Writer)
    :ok = :sys.suspend(writer)

    {caller, tasks, retry} =
      try do
        caller = Task.async(fn -> Server.task_message(task["id"], "retry") end)
        wait_for(fn -> map_size(:sys.get_state(Server.Jobs).accepting) == 1 end)
        [retry] = Map.keys(:sys.get_state(Server.Jobs).accepting)
        tasks = Process.whereis(Server.Tasks)
        # Pause the Tasks process while it waits for admission, before it can link the retry.
        assert :erlang.suspend_process(tasks)
        {caller, tasks, retry}
      after
        :ok = :sys.resume(writer)
      end

    try do
      finish_and_sweep_retry(busy, retry)
    after
      assert :erlang.resume_process(tasks)
    end

    assert {:ok, %{"job_id" => ^retry}} = Task.await(caller)
    assert_receive {:retry_events, ["task.working", "task.ready_for_review"]}

    assert {:ok, %{"job_id" => ^retry, "state" => "ready_for_review"}} =
             Server.task_get(task["id"])
  end

  defp restart_during_retry_admission(task_id) do
    caller = Task.async(fn -> catch_exit(Server.task_message(task_id, "retry")) end)
    wait_for(fn -> map_size(:sys.get_state(Server.Jobs).accepting) == 1 end)
    [retry] = Map.keys(:sys.get_state(Server.Jobs).accepting)

    tasks = Process.whereis(Server.Tasks)
    monitor = Process.monitor(tasks)
    Process.exit(tasks, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, :killed}, 1_000
    Task.await(caller)
    restarted()
    retry
  end

  defp finish_and_sweep_retry(busy, retry) do
    wait_for(fn -> match?({:ok, _}, Server.get_job(retry)) end)
    {:ok, _} = Server.cancel(busy)
    assert {:ok, %{"status" => "completed"}} = Server.await(retry, 5_000)
    send(Server.Jobs, :sweep)
    Server.capacity()
    assert {:error, {:unknown_job, ^retry}} = Server.get_job(retry)
  end

  defp wait_for(check, attempts \\ 100)
  defp wait_for(_check, 0), do: flunk("condition did not become true")

  defp wait_for(check, attempts) do
    if check.() do
      :ok
    else
      Process.sleep(5)
      wait_for(check, attempts - 1)
    end
  end

  defp stopped_before_first_turn(opts \\ []) do
    {:ok, _} = Server.start_agent("other", persona: "worker")
    {:ok, busy} = Server.submit("other", "slow:30000")
    task = start!("first", opts)
    {:ok, _} = Server.cancel(task["job_id"])
    assert {:ok, %{"started_at" => nil}} = Server.await(task["job_id"], 5_000)
    assert {:ok, %{"state" => "stopped"}} = Server.task_get(task["id"])
    {task, busy}
  end

  test "a server restart keeps a closed task's agent unavailable while retirement is retried", %{
    tmp_dir: dir
  } do
    test = self()

    pause_close = fn
      %{"state" => "done"}, _events ->
        send(test, :close_committed)

        receive do
          {:EXIT, _supervisor, :shutdown} -> exit(:shutdown)
        end

      _, _events ->
        :ok
    end

    path = Path.join(dir, "state.json")
    store = {Server.Store.File, path: path}
    boot(dir, {:after_write, pause_close}, store: store)
    task = finish!(start!("first"))
    agent = task["agent"]
    open_agent = finish!(start!("still open", runner_access: true))["agent"]
    close = Task.async(fn -> catch_exit(Server.task_close(task["id"], "done")) end)
    assert_receive :close_committed, 1_000
    assert {:ok, _} = Server.get_agent(agent)
    assert :ok = stop_supervised(Server)
    Task.await(close)

    id = task["id"]
    failed = :atomics.new(1, [])

    boot(dir, nil,
      store: store,
      before_read: fn
        ^id ->
          if :atomics.exchange(failed, 1, 1) == 0 do
            send(test, {:reading_closed_task, self()})

            receive do
              :fail_closed_read -> {:error, :disk}
            after
              5_000 -> flunk("the closed task read was not released")
            end
          else
            :ok
          end

        _ ->
          :ok
      end
    )

    assert_receive {:reading_closed_task, tasks}, 1_000

    try do
      assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
      assert {:error, {:unknown_agent, ^agent}} = Server.submit(agent, "after close")
      assert {:ok, _} = Server.get_agent(open_agent, role: :runner)
    after
      send(tasks, :fail_closed_read)
    end

    assert {:ok, %{"state" => "done"}} = Server.task_get(task["id"])

    wait_for(
      fn ->
        {:ok, %{"agents" => agents}} = Server.Store.File.load(path)
        not Map.has_key?(agents, agent)
      end,
      400
    )

    assert {:error, :task_closed} = Server.task_close(task["id"], "done")
  end

  test "a close cannot commit while its saved agent is awaiting startup", %{
    tmp_dir: dir
  } do
    store = {Server.Store.File, path: Path.join(dir, "state.json")}
    boot(dir, nil, store: store)
    %{"id" => id, "agent" => agent} = finish!(start!("first"))
    assert :ok = stop_supervised(Server)

    pause_before_snapshot = fn %{open: true} ->
      :sys.suspend(Process.whereis(Server.Manager))
    end

    boot(dir, nil, store: store, before_list: pause_before_snapshot)
    manager = Process.whereis(Server.Manager)
    close = Task.async(fn -> Server.task_close(id, "done") end)

    try do
      reply = Task.yield(close, 500)
      assert {:ok, %{"state" => "ready_for_review"}} = Server.task_get(id)
      assert {:ok, {:error, :server_unavailable}} = reply
      refute GenAgent.whereis(agent)
    after
      :ok = :sys.resume(manager)
    end

    assert {:ok, _} = Server.get_agent(agent)
    assert {:ok, %{"state" => "done"}} = Server.task_close(id, "done")
    assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
  end

  defp boot_close_with_failed_recovery_read(dir, checkpoint \\ :after_write) do
    test = self()
    fail_read = :atomics.new(1, [])

    pause_close = fn
      %{"state" => "done"}, _events ->
        :atomics.put(fail_read, 1, 1)
        send(test, {:close_paused, self()})

        receive do
          {:EXIT, _supervisor, :shutdown} -> exit(:shutdown)
        end

      _, _events ->
        :ok
    end

    before_read = fn id ->
      if :atomics.exchange(fail_read, 1, 0) == 1 do
        send(test, {:retirement_read_failed, id, self()})

        receive do
          :fail_recovery_read -> {:error, :disk}
        after
          5_000 -> flunk("the first recovery read was not released")
        end
      else
        :ok
      end
    end

    boot(dir, {checkpoint, pause_close}, before_read: before_read)
  end

  test "a Jobs restart holds later work while a committed close is being recovered", %{
    tmp_dir: dir
  } do
    boot_close_with_failed_recovery_read(dir)

    %{"id" => id, "agent" => agent} = finish!(start!("first"))
    jobs = Process.whereis(Server.Jobs)
    manager = Process.whereis(Server.Manager)
    close = Task.async(fn -> catch_exit(Server.task_close(id, "done")) end)
    assert_receive {:close_paused, tasks}, 1_000
    assert {:ok, _} = Server.get_agent(agent)

    monitor = Process.monitor(tasks)
    Process.exit(jobs, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, _}, 1_000
    Task.await(close)

    assert_receive {:retirement_read_failed, ^id, recovered_tasks}, 1_000
    assert recovered_tasks != tasks
    assert Process.whereis(Server.Jobs) != jobs
    assert Process.whereis(Server.Manager) == manager

    pending =
      try do
        assert {:ok, _} = Server.get_agent(agent)
        assert {:ok, pending} = Server.submit(agent, "after close")
        assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(pending)
        pending
      after
        send(recovered_tasks, :fail_recovery_read)
      end

    assert {:ok, %{"status" => "failed", "started_at" => nil}} = Server.await(pending, 3_000)
    assert {:ok, %{"state" => "done"}} = Server.task_get(id)
    assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
  end

  test "a Jobs restart releases a close hold when the close did not commit", %{tmp_dir: dir} do
    boot_close_with_failed_recovery_read(dir, :before_write)
    %{"id" => id, "agent" => agent} = finish!(start!("first"))
    close = Task.async(fn -> catch_exit(Server.task_close(id, "done")) end)
    assert_receive {:close_paused, tasks}, 1_000
    monitor = Process.monitor(tasks)

    Process.exit(Process.whereis(Server.Jobs), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, _}, 1_000
    Task.await(close)
    assert_receive {:retirement_read_failed, ^id, recovered_tasks}, 1_000

    pending =
      try do
        assert {:ok, pending} = Server.submit(agent, "while recovering")
        assert {:ok, %{"status" => "queued", "started_at" => nil}} = Server.get_job(pending)
        pending
      after
        send(recovered_tasks, :fail_recovery_read)
      end

    assert {:ok, %{"status" => "completed", "started_at" => started_at}} =
             Server.await(pending, 3_000)

    assert is_binary(started_at)
    assert {:ok, %{"state" => "ready_for_review"}} = Server.task_get(id)
    assert {:ok, _} = Server.get_agent(agent)
  end

  test "a Jobs restart after a supervisor code change recovers an in-memory close" do
    start_supervised!({Server, opts()})
    %{"id" => id, "agent" => agent} = finish!(start!("first"))
    incarnation = Server.agent_incarnation(agent)
    jobs = Process.whereis(Server.Jobs)
    tasks = Process.whereis(Server.Tasks)
    monitor = Process.monitor(tasks)
    close_table = :sys.get_state(jobs).task_close_table
    task_table = :sys.get_state(tasks).ref

    # Leave the hold and the committed record, before the close worker starts.
    :sys.replace_state(tasks, fn s ->
      {:ok, record} = s.mod.get(s.ref, id)
      token = make_ref()
      :ok = Server.Jobs.hold_task_close(jobs, id, agent, incarnation, token)

      closed =
        Map.merge(record, %{
          "state" => "done",
          "outcome" => "done",
          "closed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
        })

      :ok = s.mod.commit(s.ref, closed, [])
      s
    end)

    supervisor = Process.whereis(Server)

    # Model an earlier reinitialization that left a stale table for each kind.
    task_table = use_later_table(supervisor, :task_records, :ordered_set, task_table)
    close_table = use_later_table(supervisor, :task_close_holds, :set, close_table)
    :sys.replace_state(tasks, fn state -> %{state | ref: task_table} end)
    :sys.replace_state(jobs, fn state -> %{state | task_close_table: close_table} end)

    assert :ok = :sys.suspend(supervisor)

    try do
      assert :ok = :sys.change_code(supervisor, :supervisor, :previous, [])
      assert :ok = :sys.change_code(supervisor, :supervisor, :previous, [])
    after
      :ok = :sys.resume(supervisor)
    end

    Process.exit(jobs, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^tasks, _}, 1_000
    restarted()

    assert {:ok, %{"state" => "done"}} = Server.task_get(id)
    assert :sys.get_state(Server.Jobs).task_close_table == close_table
    assert :sys.get_state(Server.Tasks).ref == task_table
    wait_for(fn -> Server.get_agent(agent) == {:error, {:unknown_agent, agent}} end, 400)
  end

  defp use_later_table(supervisor, name, type, original) do
    test = self()

    :sys.replace_state(supervisor, fn state ->
      duplicate = :ets.new(name, [type, :public])
      [stale, active] = Enum.filter(:ets.all(), &(&1 in [original, duplicate]))

      if active != original, do: :ets.insert(active, :ets.tab2list(original))
      :ets.delete_all_objects(stale)
      Process.put({Server, Server, name}, stale)
      send(test, {:active_table, name, active})
      state
    end)

    assert_receive {:active_table, ^name, active}, 1_000
    active
  end

  test "a close hold interrupts the running job before recovery retires the agent", %{
    tmp_dir: dir
  } do
    boot_close_with_failed_recovery_read(dir)

    %{"id" => id, "agent" => agent, "job_id" => job} = start!("slow:30000")
    wait_for(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(job)) end)
    incarnation = Server.agent_incarnation(agent)
    jobs = Process.whereis(Server.Jobs)
    manager = Process.whereis(Server.Manager)
    close = Task.async(fn -> catch_exit(Server.task_close(id, "done")) end)
    assert_receive {:close_paused, tasks}, 1_000
    trace_session = :trace.session_create(:task_close_recovery, self(), [])
    assert :ok = :sys.suspend(manager)

    try do
      :trace.process(trace_session, jobs, true, [:receive, :send])
      Process.exit(tasks, :kill)
      assert_receive {:retirement_read_failed, ^id, recovered_tasks}, 1_000
      assert recovered_tasks != tasks

      # Queue the fallback before returning the error that schedules the hold retry.
      send(recovered_tasks, {:recover_closed_agent, id, agent, incarnation})
      send(recovered_tasks, :fail_recovery_read)

      assert_receive {:trace, ^jobs, :receive,
                      {:"$gen_cast",
                       {:retire_closed_task_agent, ^recovered_tasks, ^id, ^agent, ^incarnation}}},
                     1_000

      :sys.get_state(jobs)
      trace = :trace.delivered(trace_session, jobs)
      assert_receive {:trace_delivered, ^jobs, ^trace}, 1_000

      refute_received {:trace, ^jobs, :send,
                       {:"$gen_cast", {:retire_task_agent, ^agent, ^incarnation}}, _manager}
    after
      :ok = :sys.resume(manager)
      :trace.session_destroy(trace_session)
    end

    Task.await(close)
    assert {:ok, %{"status" => "interrupted"}} = Server.await(job, 2_000)
    wait_for(fn -> Server.get_agent(agent) == {:error, {:unknown_agent, agent}} end, 400)
    assert {:ok, %{"state" => "done"}} = Server.task_get(id)
    assert Process.whereis(Server.Jobs) == jobs
  end

  test "close recovery keeps an agent that was recreated under the task's name", %{tmp_dir: dir} do
    test = self()
    store = {Server.Store.File, path: Path.join(dir, "state.json")}
    boot(dir, nil, store: store)
    task = finish!(start!("first"))
    id = task["id"]
    agent = task["agent"]
    original = Server.agent_incarnation(agent)
    open_id = finish!(start!("still open"))["id"]
    assert :ok = stop_supervised(Server)

    # Leave a committed close on disk with its original agent still registered
    # in the saved definitions so recovery captures the old incarnation.
    {:ok, db} = Server.TaskStore.SQLite.init(path: Path.join(dir, "tasks.db"))
    assert {:ok, record} = Server.TaskStore.SQLite.get(db, id)

    closed =
      Map.merge(record, %{
        "state" => "dropped",
        "outcome" => "dropped",
        "closed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      })

    assert :ok = Server.TaskStore.SQLite.commit(db, closed, [])
    assert :ok = Server.TaskStore.SQLite.close(db)

    boot(dir, nil,
      store: store,
      before_read: fn
        ^id ->
          send(test, {:checking_closed_task, self()})

          receive do
            :read_closed_task -> :ok
          after
            5_000 ->
              send(test, :closed_read_timed_out)
              {:error, :test_timeout}
          end

        ^open_id ->
          send(test, :checked_open_task)
          :ok

        _ ->
          :ok
      end
    )

    assert_receive {:checking_closed_task, tasks}, 1_000
    assert Server.agent_incarnation(agent) == original
    assert :ok = Server.stop_agent(agent)
    assert {:ok, _} = Server.start_agent(agent, persona: "worker")
    replacement = Server.agent_incarnation(agent)
    assert is_binary(replacement) and replacement != original
    manager = Process.whereis(Server.Manager)
    :erlang.trace(manager, true, [:receive])

    try do
      send(tasks, :read_closed_task)

      assert_receive {:trace, ^manager, :receive,
                      {:"$gen_cast", {:retire_task_agent, ^agent, ^original}}},
                     1_000

      refute_received :closed_read_timed_out
      :sys.get_state(tasks)
      refute_received :checked_open_task
      assert Server.agent_incarnation(agent) == replacement
    after
      :erlang.trace(manager, false, [:receive])
    end
  end

  test "agent retirement is persisted after a temporary file store failure", %{tmp_dir: dir} do
    test = self()
    failing = :atomics.new(1, [])
    path = Path.join(dir, "state.json")

    before_save = fn %{"agents" => agents} ->
      if map_size(agents) == 0 and :atomics.get(failing, 1) == 1 do
        send(test, :retirement_save_failed)
        {:error, :disk}
      else
        :ok
      end
    end

    store = {GenAgentServer.FailingAgentStore, path: path, before_save: before_save}
    boot(dir, nil, store: store)
    task = finish!(start!("first"))
    agent = task["agent"]
    :atomics.put(failing, 1, 1)

    assert {:ok, _} = Server.task_close(task["id"], "done")
    assert_receive :retirement_save_failed, 1_000
    assert {:error, {:unknown_agent, ^agent}} = Server.get_agent(agent)
    assert {:ok, %{"agents" => %{^agent => _}}} = Server.Store.File.load(path)
    :atomics.put(failing, 1, 0)

    wait_for(
      fn ->
        match?(
          {:ok, %{"agents" => agents}} when map_size(agents) == 0,
          Server.Store.File.load(path)
        )
      end,
      400
    )
  end

  test "a paused retirement retry leaves Manager responsive and preserves write order", %{
    tmp_dir: dir
  } do
    test = self()
    attempt = :atomics.new(1, [])
    path = Path.join(dir, "state.json")

    before_save = fn %{"agents" => agents} ->
      case {Map.keys(agents), :atomics.get(attempt, 1)} do
        {["unrelated"], 1} ->
          :atomics.put(attempt, 1, 2)
          {:error, :disk}

        {["unrelated"], 2} ->
          :atomics.put(attempt, 1, 3)
          send(test, {:retirement_retry, self()})

          receive do
            :finish_retry -> :ok
          after
            5_000 -> flunk("the retirement retry was not released")
          end

        _ ->
          :ok
      end
    end

    store = {Server.FailingAgentStore, path: path, before_save: before_save}
    boot(dir, nil, store: store)
    assert {:ok, _} = Server.start_agent("unrelated", persona: "worker")
    task = finish!(start!("first"))
    :atomics.put(attempt, 1, 1)
    assert {:ok, %{"state" => "done"}} = Server.task_close(task["id"], "done")
    assert_receive {:retirement_retry, saver}, 2_000

    labels = %{"group" => "new"}
    update = Task.async(fn -> Server.update_agent("unrelated", %{"labels" => labels}) end)

    read =
      Task.async(fn ->
        wait_for(fn ->
          match?({:ok, %{"labels" => ^labels}}, Server.get_agent("unrelated"))
        end)
      end)

    try do
      assert {:ok, :ok} = Task.yield(read, 1_000)
      assert Task.yield(update, 0) == nil

      manager = Process.whereis(Server.Manager)
      assert :ok = :sys.suspend(manager)

      try do
        send(saver, :finish_retry)
        assert {:ok, {:ok, %{"labels" => ^labels}}} = Task.yield(update, 1_000)
      after
        :ok = :sys.resume(manager)
      end
    after
      send(saver, :finish_retry)
    end

    assert {:ok, %{"agents" => %{"unrelated" => %{"labels" => ^labels}} = agents}} =
             Server.Store.File.load(path)

    refute Map.has_key?(agents, task["agent"])
  end

  test "a live upgrade retains Manager's existing store handle", %{tmp_dir: dir} do
    path = Path.join(dir, "state.json")
    boot(dir, nil, store: {Server.Store.File, path: path})
    assert {:ok, _} = Server.start_agent("unrelated", persona: "worker")
    manager = Process.whereis(Server.Manager)

    :sys.replace_state(manager, fn s ->
      s
      |> Map.drop([:store_writer, :session_writes])
      |> Map.put(:store, {Server.Store.File, path})
    end)

    assert :ok = :sys.suspend(manager)

    try do
      assert :ok = :sys.change_code(manager, Server.Manager, :previous, [])
    after
      :ok = :sys.resume(manager)
    end

    assert {:ok, _} = Server.put_persona("added", %{})
    assert {:ok, %{"personas" => %{"added" => _}}} = Server.Store.File.load(path)
    assert Process.whereis(Server.Manager) == manager
  end

  # Finding 2: the binding outlives a restart when the agents are saved.
  test "a task keeps its agent across a restart", %{tmp_dir: dir} do
    opts =
      opts(
        store: {Server.Store.File, path: Path.join(dir, "state.json")},
        task_store: {Server.TaskStore.SQLite, path: Path.join(dir, "tasks.db")}
      )

    start_supervised!({Server, opts})
    task = finish!(start!("x", runner_access: true))
    :ok = stop_supervised(Server)
    # Agents outlive the server inside one VM.
    stop_all()
    start_supervised!({Server, opts})

    assert {:ok, %{"id" => _}} = Server.task_get(task["id"], role: :runner)
    assert {:ok, %{"route" => "prompt"}} = Server.task_message(task["id"], "again")
    assert {:ok, _} = Server.task_close(task["id"], "done")
    assert Server.list_agents() == []
  end
end

# A job record of a task agent that lost its incarnation.
defmodule GenAgentServer.UnidentifiedJobStore do
  @behaviour GenAgentServer.JobStore

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def load(_) do
    job = %{
      "id" => "job_old",
      "agent" => "task-old",
      "status" => "completed",
      "submitted_at" => "2026-01-01T00:00:00Z",
      "finished_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    {:ok, [%{"job" => job, "task" => true}]}
  end

  @impl true
  def put(_, _), do: :ok
  @impl true
  def delete(_, _), do: :ok
end

defmodule GenAgentServer.TasksIdentityTest do
  use ExUnit.Case, async: false

  import GenAgentServer.TasksReview

  alias GenAgentServer, as: Server
  alias GenAgentServer.TaskStore.SQLite

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup do
    stop_all()
    on_exit(&stop_all/0)
    :ok
  end

  defp boot(extra), do: start_supervised!({Server, opts(extra)})

  defp flaky(dir, at) do
    store =
      {GenAgentServer.CrashingTaskStore,
       path: Path.join(dir, "tasks.db"), trip: :atomics.new(1, []), at: at}

    boot(task_store: store)
  end

  # Waits for the restarted task process.
  defp restarted do
    case Server.task_list() do
      {:error, :tasks_disabled} ->
        Process.sleep(5)
        restarted()

      {:ok, tasks} ->
        tasks
    end
  end

  defp suspend_manager do
    manager = Process.whereis(Module.concat(Server, Manager))
    :ok = :sys.suspend(manager)
    on_exit(fn -> Process.alive?(manager) && :sys.resume(manager) end)
    manager
  end

  defp processing(job) do
    case Server.get_agent("w") do
      {:ok, %{"state" => "processing"}} ->
        :ok

      _ ->
        Process.sleep(5)
        processing(job)
    end
  end

  # Finding 1
  test "a record without an incarnation is not reachable", %{tmp_dir: dir} do
    path = Path.join(dir, "tasks.db")
    {:ok, db} = SQLite.init(path: path)
    at = "2026-01-01T00:00:00.000000Z"

    record = %{
      "id" => "task_old",
      "agent" => "task-old",
      "state" => "ready_for_review",
      "title" => "t",
      "owner" => "main",
      "tags" => [],
      "priority" => "normal",
      "parent_id" => nil,
      "job_id" => nil,
      "settled_job" => nil,
      "options" => [],
      "outputs" => [],
      "question" => nil,
      "last_report" => nil,
      "report_job" => nil,
      "outcome" => nil,
      "close_note" => nil,
      "closed_at" => nil,
      "created_at" => at,
      "updated_at" => at
    }

    :ok = SQLite.commit(db, record, [])
    SQLite.close(db)
    boot(task_store: {SQLite, path: path})

    assert {:ok, []} = Server.task_list(role: :runner)
    assert {:error, {:unknown_task, _}} = Server.task_get("task_old", role: :runner)
    assert {:error, {:unknown_agent, _}} = Server.task_message("task_old", "hi")

    {:ok, _} = Server.start_agent("task-old", persona: "worker")
    assert {:ok, %{"state" => "done"}} = Server.task_close("task_old", "done")
    assert {:ok, _} = Server.get_agent("task-old")
  end

  # Finding 1
  test "a task job without an incarnation is hidden from runners" do
    boot(job_store: {GenAgentServer.UnidentifiedJobStore, []})

    assert [_] = Server.list_jobs()
    assert Server.list_jobs(actor: :runner) == []
  end

  # Finding 2
  test "a failed save after acceptance keeps the record and its key", %{tmp_dir: dir} do
    flaky(dir, :fail_events)
    opts = [persona: "worker", idempotency_key: "k"]

    assert {:error, {:task_store_failed, _}} = Server.task_start("A title", "p", opts)
    assert {:ok, task} = Server.task_start("A title", "p", opts)

    assert task["state"] == "stopped"
    assert task["last_report"] == "start interrupted"
    assert [_] = Server.list_jobs()
    assert [_] = Server.list_agents()
    assert {:ok, [%{"state" => "stopped"}]} = Server.task_list()
  end

  # Finding 2: the store stays down.
  test "a start that could not be saved is shown as stopped", %{tmp_dir: dir} do
    flaky(dir, :fail_after_first)
    opts = [persona: "worker", idempotency_key: "k"]

    assert {:error, {:task_store_failed, _}} = Server.task_start("A title", "p", opts)
    assert {:ok, %{"state" => "stopped"} = task} = Server.task_start("A title", "p", opts)
    assert {:ok, %{"state" => "stopped"}} = Server.task_get(task["id"])
    assert [_] = Server.list_jobs()
  end

  # Finding 3
  test "a job evicted while being listed stays hidden from runners" do
    boot(job_ttl_ms: 0)
    task = start!("x")
    {:ok, _} = Server.await(task["job_id"], 5_000)
    send(Module.concat(Server, Jobs), :sweep)
    Server.capacity()

    assert Server.job_hidden_from_runners?(task["job_id"])
  end

  # Finding 4
  test "recovery does not adopt a runner's job with the task's label", %{tmp_dir: dir} do
    test = self()

    inject = fn record ->
      # A runner cannot set the private markers either: they are dropped.
      forged = [task_id: record["id"], incarnation: record["incarnation"]]
      opts = [label: record["id"], actor: :runner] ++ forged
      # Runners cannot steer a task agent at all.
      send(test, {:injected, Server.submit(record["agent"], "slow:3000", opts)})
    end

    flaky(dir, {:inject, inject})

    catch_exit(Server.task_start("A title", "slow:2000", persona: "worker", runner_access: true))

    assert [%{"id" => id}] = restarted()
    assert_received {:injected, {:error, {:unknown_agent, _}}}
    assert {:ok, task} = Server.task_get(id)
    assert task["job"]["id"] == task["job_id"]
  end

  # Finding 5
  test "a message bound to an agent launch does not reach a later one" do
    Process.register(self(), :live_sink)
    boot(backends: %{"fake" => %{module: GenAgentServer.FakeLiveBackend}})

    {:ok, _} = Server.start_agent("w", persona: "worker", incarnation: "one")
    :ok = Server.delete_agent("w")
    {:ok, _} = Server.start_agent("w", persona: "worker", incarnation: "two")
    {:ok, job} = Server.submit("w", "slow:2000")
    processing(job)

    assert {:error, {:unknown_agent, "w"}} =
             Server.message("w", "secret", incarnation: "one")

    refute_received {:deliver, _, _, _}
    assert {:ok, %{"route" => "live"}} = Server.message("w", "hi", incarnation: "two")
  end

  # Finding 6
  test "a manager that does not answer crashes neither tasks nor usage" do
    boot([])
    task = finish!(start!("x"))
    manager = suspend_manager()

    assert {:error, :server_unavailable} = Server.task_message(task["id"], "again")
    assert %{"agents" => agents} = Server.usage(actor: :runner)
    assert agents == %{}

    :ok = :sys.resume(manager)
    assert {:ok, [_]} = Server.task_list()
  end

  # Finding 6
  test "runner usage without a task store does not ask the manager" do
    boot(task_store: nil)
    {:ok, _} = Server.start_agent("w", persona: "worker")
    {:ok, _} = Server.ask("w", "x")
    suspend_manager()

    assert %{"total" => %{"jobs" => %{"completed" => 1}}} = Server.usage(actor: :runner)
  end
end
