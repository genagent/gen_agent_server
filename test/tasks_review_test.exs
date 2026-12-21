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

# Kills the task process, once, right after or instead of a write.
defmodule GenAgentServer.CrashingTaskStore do
  @behaviour GenAgentServer.TaskStore

  alias GenAgentServer.TaskStore.SQLite

  @impl true
  def init(opts) do
    with {:ok, db} <- SQLite.init(opts),
         do: {:ok, {db, opts[:trip], opts[:at], opts[:before_read]}}
  end

  # :before_events - the write that reports the task as started never happens.
  # :first_write - the first write happens and nothing after it.
  # {:inject, fun} - as :before_events, running `fun` with the record first.
  # :fail_events - the first write with events returns an error.
  # :fail_after_first - every write but the first returns an error.
  # {:reject_when, fun} - selected writes return a store error.
  @impl true
  # One clause per trip mode.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def commit({db, trip, at, _before_read}, record, events) do
    cond do
      match?({:inject, _}, at) and events != [] and once?(trip) ->
        elem(at, 1).(record)
        raise "crash"

      at == :fail_events and events != [] and once?(trip) ->
        {:error, :disk}

      at == :fail_after_first and not once?(trip) ->
        {:error, :disk}

      at == :before_events and events != [] and once?(trip) ->
        raise "crash"

      at == :first_write and once?(trip) ->
        :ok = SQLite.commit(db, record, events)
        raise "crash"

      match?({:reject_when, _}, at) and elem(at, 1).(record) ->
        {:error, :disk}

      true ->
        SQLite.commit(db, record, events)
    end
  end

  defp once?(trip), do: :atomics.add_get(trip, 1, 1) == 1

  @impl true
  def get({db, _, _, nil}, id), do: SQLite.get(db, id)

  def get({db, _, _, before_read}, id) do
    with :ok <- before_read.(id), do: SQLite.get(db, id)
  end

  @impl true
  def list({db, _, _, _}, filters), do: SQLite.list(db, filters)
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
    {before_read, extra} = Keyword.pop(extra, :before_read)

    store =
      {GenAgentServer.CrashingTaskStore,
       path: Path.join(dir, "tasks.db"),
       trip: :atomics.new(1, []),
       at: at,
       before_read: before_read}

    start_supervised!({Server, opts(Keyword.put(extra, :task_store, store))})
  end

  defp crash_start(prompt) do
    catch_exit(Server.task_start("A title", prompt, persona: "worker", idempotency_key: "k"))
    restarted()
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

  test "a task settles an evicted job after its store recovers", %{tmp_dir: dir} do
    caller = self()
    fault = :atomics.new(1, [])
    :atomics.put(fault, 1, 1)

    reject = fn
      %{"state" => "stopped"} ->
        failing? = :atomics.get(fault, 1) == 1
        send(caller, {:settlement_attempt, failing?})
        failing?

      _ ->
        false
    end

    boot(dir, {:reject_when, reject}, job_ttl_ms: 0)
    %{"id" => task, "job_id" => job} = start!("slow:30000")
    assert {:ok, _} = Server.task_update(task, state: "needs_input", question: "Which one?")
    assert {:ok, _} = Server.cancel(job)
    assert {:ok, _} = Server.await(job, 5_000)
    assert_receive {:settlement_attempt, true}, 1_000

    send(Server.Jobs, :sweep)
    Server.capacity()
    assert {:error, {:unknown_job, ^job}} = Server.get_job(job)
    assert {:ok, [%{"id" => ^task, "state" => "needs_input"}]} = Server.task_list()
    assert {:error, {:task_store_failed, :disk}} = Server.task_message(task, "try again")
    assert Server.list_jobs() == []

    :atomics.put(fault, 1, 0)
    assert_receive {:settlement_attempt, false}, 3_000
    assert {:ok, [%{"id" => ^task, "state" => "stopped"}]} = Server.task_list()
    assert {:ok, %{"question" => nil, "events" => events}} = Server.task_get(task)
    assert Enum.count(events, &(&1["kind"] == "task.stopped")) == 1
  end

  test "a task settles and redacts a completed job after its first store read fails", %{
    tmp_dir: dir
  } do
    caller = self()
    fault = :atomics.new(1, [])

    before_read = fn id ->
      failing? = :atomics.get(fault, 1) == 1
      send(caller, {:settlement_read, id, failing?})
      if failing?, do: {:error, :disk}, else: :ok
    end

    boot(dir, nil, before_read: before_read, max_concurrent: 1, job_ttl_ms: 0)
    Process.register(self(), Server.FakeBackend.TurnObserver)
    assert {:ok, _} = Server.start_agent("occupier", persona: "worker")
    assert {:ok, occupied} = Server.submit("occupier", "block:occupy")
    assert_receive {:backend_turn_started, "occupy", _}, 1_000
    %{"id" => task, "job_id" => job} = start!("finished")

    :atomics.put(fault, 1, 1)
    assert {:ok, _} = Server.cancel(occupied)
    assert {:ok, %{"status" => "completed"}} = Server.await(job, 5_000)
    assert_receive {:settlement_read, ^task, true}, 1_000

    send(Server.Jobs, :sweep)
    Server.capacity()
    assert {:error, {:unknown_job, ^job}} = Server.get_job(job)

    :atomics.put(fault, 1, 0)
    assert_receive {:settlement_read, ^task, false}, 3_000
    assert {:ok, [%{"id" => ^task, "state" => "ready_for_review"}]} = Server.task_list()
    assert {:ok, %{"last_report" => report}} = Server.task_get(task)
    assert report =~ ~s(report_key "[redacted]")
  end

  test "a manual stop keeps a delivered key after eviction and a refused follow-up", %{
    tmp_dir: dir
  } do
    caller = self()

    reject = fn
      %{"state" => "ready_for_review"} ->
        send(caller, :rejected_completion)
        true

      _ ->
        false
    end

    boot(dir, {:reject_when, reject}, max_concurrent: 1, max_pending: 1, job_ttl_ms: 0)
    %{"id" => task, "job_id" => job} = start!("first")
    assert {:ok, %{"result" => %{"text" => text}}} = Server.await(job, 5_000)
    assert [_, key] = Regex.run(~r/report_key "([^"]+)"/, text)
    assert_receive :rejected_completion, 1_000
    send(Server.Jobs, :sweep)
    Server.capacity()
    assert {:error, {:unknown_job, ^job}} = Server.get_job(job)
    assert {:ok, %{"state" => "stopped"}} = Server.task_stop(task)

    Process.register(self(), Server.FakeBackend.TurnObserver)
    assert {:ok, _} = Server.start_agent("occupier", persona: "worker")
    assert {:ok, _} = Server.submit("occupier", "block:occupy")
    assert_receive {:backend_turn_started, "occupy", _}, 1_000
    assert {:ok, _} = Server.submit("occupier", "queued")

    assert {:error, {:queue_full, 1}} = Server.task_message(task, "try again")
    assert {:ok, _} = Server.task_update(task, report_key: key, report: "still bound")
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
