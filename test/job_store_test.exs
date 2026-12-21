defmodule GenAgentServer.JobStoreTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias GenAgentServer, as: Server
  alias GenAgentServer.JobStore.Writer

  @moduletag :tmp_dir
  @agent "durable-test"

  defmodule Broken do
    @behaviour GenAgentServer.JobStore
    def init(opts), do: {:ok, opts[:test]}
    def load(_), do: {:ok, []}

    def put(test, _) do
      send(test, {:saving, self()})

      receive do
        :release -> {:error, "sensitive detail"}
        :success -> :ok
      end
    end

    def delete(test, ids) do
      send(test, {:deleted, ids})
      {:error, :full}
    end
  end

  # A file store that stalls every write while the test holds it shut.
  defmodule Stalling do
    @behaviour GenAgentServer.JobStore
    alias GenAgentServer.JobStore.File, as: F
    def init(opts), do: F.init(opts)
    def load(path), do: F.load(path)
    def put(path, record), do: gate(fn -> F.put(path, record) end)
    def put_durable(path, record), do: gate(fn -> F.put_durable(path, record) end)
    def delete(path, ids), do: gate(fn -> F.delete(path, ids) end)

    def delete_durable(path, ids) do
      case :persistent_term.get({__MODULE__, :deletes}, nil) do
        nil -> :ok
        test -> send(test, {:delete_durable, ids})
      end

      F.delete_durable(path, ids)
    end

    defp gate(write) do
      case :persistent_term.get({__MODULE__, :stalled}, nil) do
        nil ->
          write.()

        test ->
          ref = Process.monitor(test)
          send(test, {:saving, self()})

          receive do
            :go -> Process.demonitor(ref, [:flush])
            {:DOWN, ^ref, :process, ^test, _reason} -> :ok
          end

          write.()
      end
    end
  end

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "jobs.jsonl")

    opts = [
      store: {Server.Store.File, path: Path.join(dir, "agents.json")},
      job_store: {Server.JobStore.File, path: path},
      backends: %{"fake" => Server.FakeBackend},
      base: %{"backend" => "fake"}
    ]

    on_exit(fn -> GenAgent.stop(@agent) end)
    %{path: path, opts: opts}
  end

  defp boot(opts) do
    sup = start_supervised!({Server, opts}, restart: :temporary)
    assert {:ok, _} = Server.start_agent(@agent, runner_access: true)
    sup
  end

  defp drain do
    Server.capacity()
    :sys.get_state(Writer)
    :ok
  end

  test "recovered jobs keep their result and report that the event journal was reset", %{
    opts: opts
  } do
    boot(opts)
    assert {:ok, id} = Server.submit(@agent, "tool")
    assert {:ok, %{"status" => "completed"} = job} = Server.await(id, 5_000)
    assert {:ok, %{"events" => [_ | _], "cursor" => cursor}} = Server.job_events(id)

    crash_jobs()

    assert {:ok, %{"status" => "completed", "events" => [], "gap" => true} = reset} =
             Server.job_events(id, cursor: cursor)

    assert reset["cursor"] != cursor
    assert {:ok, %{"gap" => false}} = Server.job_events(id, cursor: reset["cursor"])
    assert {:ok, ^job} = Server.get_job(id)
  end

  defp sweep do
    send(Server.Jobs, :sweep)
    drain()
  end

  defp crash_jobs do
    old = Process.whereis(Server.Jobs)
    mon = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^mon, :process, ^old, _}, 2000
    # Synchronize through the supervisor, which starts the replacement
    # synchronously once it receives the exit signal.
    await_replacement(old, 1000)
  end

  defp await_replacement(_, 0), do: flunk("scheduler failed to restart")

  defp await_replacement(old, attempts) do
    case List.keyfind(Supervisor.which_children(Server), Server.Jobs, 0) do
      {_, pid, _, _} when is_pid(pid) and pid != old -> :ok
      _ -> await_replacement(old, attempts - 1)
    end
  end

  defp client(role) do
    {:ok, c} = Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: role})
    on_exit(fn -> Snodo.Client.close(c) end)
    c
  end

  defp call(client, tool, args) do
    assert {:ok, %{"isError" => false, "structuredContent" => result}} =
             Snodo.Client.call_tool(client, tool, args)

    result
  end

  test "default job history is memory-only even with agent persistence", %{opts: opts, path: path} do
    boot(Keyword.delete(opts, :job_store))

    assert %{
             "kind" => "memory",
             "queue" => 0,
             "ok" => true,
             "failures" => 0,
             "last_error_at" => nil
           } =
             Server.monitor()["job_store"]

    assert {:ok, _} = Server.ask(@agent, "private")
    crash_jobs()
    assert Server.list_jobs() == []
    refute File.exists?(path)
  end

  test "shutdown retains acceptance even when dispatch fails immediately", %{opts: opts} do
    boot([vm_stopping?: fn -> true end] ++ opts)
    target = GenServer.call(Server.Manager, {:job_target, @agent})
    send(Server.Jobs, {:agent_target, @agent, %{target | pid: nil, seq: target.seq + 1}})
    assert {:ok, id} = Server.submit(@agent, "never sent")
    # The writer answers the submit; the failed dispatch follows in Jobs.
    assert {:ok, %{"status" => "failed", "started_at" => nil}} = Server.await(id, 1_000)
    crash_jobs()
    assert {:ok, %{"status" => "lost", "started_at" => nil}} = Server.get_job(id)
  end

  test "shutdown keeps completed work and recovers running and waiting jobs as lost", %{
    opts: opts
  } do
    boot([vm_stopping?: fn -> true end] ++ opts)
    {:ok, done} = Server.ask(@agent, "saved")
    {:ok, first} = Server.submit(@agent, "slow:15000")
    {:ok, running} = Server.submit(@agent, "slow:15000")
    {:ok, queued} = Server.submit(@agent, "never sent")
    # A job promoted from the scheduler queue must update its start time.
    {:ok, _} = Server.cancel(first)
    {:ok, %{"status" => "interrupted"}} = Server.await(first, 2000)
    Server.capacity()
    assert {:ok, %{"started_at" => started}} = Server.get_job(running)
    assert is_binary(started)
    GenAgent.stop(@agent, GenAgentServer.Agents)

    for id <- [running, queued] do
      assert {:ok, %{"status" => "failed"}} = Server.await(id, 2000)
    end

    crash_jobs()
    assert {:ok, ^done} = Server.get_job(done["id"])
    assert {:ok, %{"status" => "lost", "started_at" => ^started}} = Server.get_job(running)
    assert {:ok, %{"status" => "lost", "started_at" => nil}} = Server.get_job(queued)
    assert Server.usage()["total"]["jobs"] == %{"completed" => 1}
  end

  test "runner monitor counts a restored throwaway job without its agent", %{opts: opts} do
    boot([personas: %{"reader" => %{"backend" => "fake"}}] ++ opts)
    {:ok, id} = Server.run("hi", actor: :runner, persona: "reader")
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 2000)
    assert Server.monitor(role: :runner)["retained_terminal"]["completed"] == 1
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    start_supervised!({Server, opts})
    assert Server.monitor(role: :runner)["retained_terminal"]["completed"] == 1
  end

  test "only UTF-8 binaries, atoms and numbers are accepted as labels", %{opts: opts} do
    boot(opts)

    for label <- [{:pr, 1}, %{}, <<255>>, [], [97, 98], ["ab", "cd"], [0x110000]] do
      assert {:error, :invalid_label} = Server.submit(@agent, "invalid", label: label)
    end

    assert {:ok, %{"isError" => true}} =
             Snodo.Client.call_tool(client(:admin), "submit", %{
               "agent" => @agent,
               "prompt" => "invalid",
               "label" => ["x", "y"]
             })

    assert [] = Server.list_jobs()

    jobs =
      for {label, expected} <- [{"hi", "hi"}, {:review, "review"}, {42, "42"}, {1.5, "1.5"}] do
        assert {:ok, %{"label" => ^expected} = job} = Server.ask(@agent, "hi", label: label)
        job
      end

    crash_jobs()
    for job <- jobs, do: assert({:ok, ^job} = Server.get_job(job["id"]))
    assert Server.monitor()["job_store"]["failures"] == 0
  end

  test "quarantine across two boots and repair preserve runner counts", %{
    opts: opts,
    tmp_dir: dir
  } do
    boot(opts)
    {:ok, _} = Server.ask(@agent, "hi", actor: :runner)
    drain()
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    path = Path.join(dir, "agents.json")
    saved = JSON.decode!(File.read!(path))
    File.write!(path, JSON.encode!(put_in(saved, ["agents", @agent, "backend"], "missing")))

    for n <- 1..2 do
      start_supervised!({Server, opts})
      assert {:ok, %{"status" => "invalid"}} = Server.get_agent(@agent)
      if n == 1, do: stop_supervised!(Server)
    end

    assert {:ok, _} = Server.update_agent(@agent, %{"backend" => "fake"})
    assert Server.monitor(role: :runner)["retained_terminal"]["completed"] == 1
    assert :ok = Server.stop_agent(@agent)
    assert {:ok, _} = Server.start_agent(@agent, runner_access: true)
    assert Server.monitor(role: :runner)["retained_terminal"]["completed"] == 0
  end

  test "compaction cleans only this log's abandoned temp files", %{path: path, opts: opts} do
    suffix = ".aBcD0123_-456789.tmp"
    abandoned = path <> suffix
    others = [path <> ".other.tmp", path <> ".other" <> suffix, path <> suffix <> ".bak"]
    for file <- [abandoned | others], do: File.write!(file, "sensitive")
    boot(opts)
    refute File.exists?(abandoned)
    for file <- others, do: assert(File.read!(file) == "sensitive")
    {:ok, job} = Server.ask(@agent, "retain")
    crash_jobs()
    assert [%{"put" => %{"job" => ^job}}] = Enum.map(File.stream!(path), &JSON.decode!/1)
    assert {:ok, ^job} = Server.get_job(job["id"])
  end

  test "recovery cancels a request still queued behind an unrelated agent turn", %{opts: opts} do
    boot(opts)
    {:ok, blocker} = GenAgent.tell(@agent, "slow:15000")
    {:ok, id} = Server.submit(@agent, "never execute")
    # submit returns once the job store accepted the job; the scheduler then
    # submits it to the agent and records the request ref in its row.
    table = Server.Jobs.table(Server.Jobs)
    wait_until(fn -> match?([{_, _, %{ref: r}}] when is_reference(r), :ets.lookup(table, id)) end)
    [{_, _, %{ref: ref}}] = :ets.lookup(table, id)
    assert %{queued: 1, current_request: ^blocker} = GenAgent.status(@agent, 1_000)
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:gen_agent, :turn, :cancelled], &__MODULE__.cancelled/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
    crash_jobs()
    assert_receive {:cancelled, ^ref}, 2000
    assert {:error, :cancelled} = GenAgent.poll(@agent, ref)
    assert %{queued: 0, current_request: ^blocker} = GenAgent.status(@agent)
    assert {:ok, %{"status" => "lost"}} = Server.get_job(id)
    assert Server.usage()["total"]["jobs"] == %{}
  end

  test "jobs recovered as lost are the first changes of the run, read with from: :oldest", %{
    opts: opts
  } do
    boot(opts)
    {:ok, id} = Server.submit(@agent, "slow:15000")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(id)) end)
    crash_jobs()

    lost = %{"id" => id, "status" => "lost", "labels" => %{}}
    # A fresh snapshot's cursor is already past them.
    %{"cursor" => cursor} = Server.job_changes()
    assert Server.job_changes(cursor: cursor)["changes"] == []

    assert %{"changes" => [^lost], "complete" => true} = Server.job_changes(from: :oldest)

    assert {:ok, _ref, %{"changes" => [^lost], "complete" => true}} =
             Server.subscribe_job_changes(from: :oldest)
  end

  def cancelled(_, _, %{ref: ref}, test), do: send(test, {:cancelled, ref})

  test "whole server crash restores each outcome and creator projections", %{
    opts: opts,
    path: path
  } do
    sup = boot(opts)
    {:ok, completed} = Server.ask(@agent, "priced", label: "private")
    {:ok, failed} = Server.ask(@agent, "provider-error", actor: :runner)
    {:ok, running} = Server.submit(@agent, "slow:15000", actor: :runner)
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(running)) end)
    {:ok, queued} = Server.submit(@agent, "pending")
    {:ok, cancelled} = Server.cancel(queued)
    {:ok, _} = Server.cancel(running)
    {:ok, interrupted} = Server.await(running, 2000)
    jobs = [completed, failed, cancelled, interrupted]
    assert Enum.map(jobs, & &1["status"]) == ~w(completed failed cancelled interrupted)
    runner = client(:runner)
    admin = client(:admin)
    projected = for job <- jobs, do: call(runner, "job_get", %{"job_id" => job["id"]})["job"]
    refute Map.has_key?(hd(projected), "result")
    assert Enum.at(projected, 1)["error"] == "backend_error"
    {:ok, abandoned} = Server.submit(@agent, "slow:15000")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(abandoned)) end)
    drain()
    assert Enum.count(File.stream!(path)) == 13
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    refute File.read!(path) =~ "sk-TEST-SECRET"

    monitors =
      for pid <- [sup | Enum.map(Supervisor.which_children(sup), &elem(&1, 1))],
          do: Process.monitor(pid)

    Process.exit(sup, :kill)
    for mon <- monitors, do: assert_receive({:DOWN, ^mon, :process, _, _}, 2000)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    start_supervised!({Server, opts})
    assert {:ok, _} = Server.get_agent(@agent)

    for {job, view} <- Enum.zip(jobs, projected), tool <- ~w(job_wait job_get) do
      assert Server.get_job(job["id"]) == {:ok, job}
      assert call(admin, tool, %{"job_id" => job["id"]})["job"] == job
      assert call(runner, tool, %{"job_id" => job["id"]})["job"] == view
    end

    assert {:ok, %{"status" => "lost"}} = Server.await(abandoned, 2000)
    assert Server.usage()["total"]["jobs"] == %{}
    assert Server.monitor(role: :runner)["retained_terminal"]["failed"] == 1
  end

  test "Jobs crash interrupts an active turn, loses queued work and never replays or charges", %{
    opts: opts,
    path: path
  } do
    boot(opts)
    agent = GenAgent.whereis(@agent)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:gen_agent_server, :job, :first_event],
        &__MODULE__.event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    {:ok, id} = Server.submit(@agent, "session-slow:15000", actor: :runner)
    assert_receive {:started, ^id}, 2000
    [{_, _, %{ref: ref}}] = :ets.lookup(Server.Jobs.table(Server.Jobs), id)

    send(
      Server.Jobs,
      {:gen_agent, :event, @agent, ref, %{kind: :text, data: %{text: "private-event"}}}
    )

    {:ok, queued} = Server.submit(@agent, String.duplicate("x", 200) <> "hidden-prompt")
    cursor = Server.job_changes()["cursor"]
    drain()
    log = File.read!(path)

    assert Enum.map(File.stream!(path), &JSON.decode!(&1)["put"]["job"]["status"]) ==
             ~w(queued running queued)

    refute log =~ "hidden-prompt"
    refute log =~ "private-event"
    crash_jobs()

    assert %{"resync_required" => true, "snapshot" => %{"retained_terminal" => %{"lost" => 2}}} =
             Server.job_changes(cursor: cursor)

    assert Server.capacity()["running"] == 0

    assert {:ok,
            %{"status" => "lost", "error" => "lost", "usage" => nil, "cost_usd" => nil} = lost} =
             Server.await(id, 2000)

    assert Server.job_error_code(id) == "lost"
    assert {:ok, %{"status" => "lost"}} = Server.cancel(queued)
    runner = client(:runner)
    assert call(runner, "job_wait", %{"job_id" => id})["job"]["error"] == "lost"
    assert length(call(runner, "job_list", %{"status" => "lost"})["jobs"]) == 2
    send(Server.Jobs, {:gen_agent, :completion, @agent, ref, {:error, :interrupted}})
    assert {:ok, %{"status" => "completed"}} = Server.ask(@agent, "next", timeout: 2000)
    assert GenAgent.whereis(@agent) == agent
    assert Server.usage()["total"]["jobs"] == %{"completed" => 1}
    crash_jobs()
    assert {:ok, ^lost} = Server.get_job(id)
    assert Server.usage()["total"]["jobs"] == %{"completed" => 1}
  end

  def event(_, _, %{job_id: id}, test), do: send(test, {:started, id})

  test "sweeps remove overflow and expired records and compact the log", %{opts: opts, path: path} do
    boot([max_jobs: 1] ++ opts)
    {:ok, _} = Server.ask(@agent, "first")
    {:ok, _} = Server.ask(@agent, "second")
    sweep()
    [kept] = Server.list_jobs()
    assert Enum.count(File.stream!(path)) == 1
    crash_jobs()
    assert Server.list_jobs() == [kept]
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    start_supervised!({Server, [job_ttl_ms: 0, max_concurrent: 0] ++ opts})
    {:ok, queued} = Server.submit(@agent, "never dispatched")
    crash_jobs()
    assert {:ok, %{"status" => "lost"}} = Server.get_job(queued)
    sweep()
    assert File.read!(path) == ""
    crash_jobs()
    assert Server.list_jobs() == []
  end

  test "partial tail is discarded, middle corruption fails startup without rewriting", %{
    opts: opts,
    path: path
  } do
    boot(opts)
    {:ok, job} = Server.ask(@agent, "hello")
    drain()
    File.write!(path, ~s({"put":), [:append])
    crash_jobs()
    assert [job] == Server.list_jobs()
    assert Enum.count(File.stream!(path)) == 1
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    line = File.read!(path)
    corrupt = line <> "bad\n" <> line
    File.write!(path, corrupt)
    assert {:error, reason} = start_supervised({Server, opts})
    assert inspect(reason) =~ "job_store_load_failed"
    assert inspect(reason) =~ "corrupt_job_log"
    assert File.read!(path) == corrupt
  end

  test "a fragment left by a failed rollback is cut before the next append", %{
    opts: opts,
    path: path
  } do
    boot(opts)
    {:ok, first} = Server.ask(@agent, "hello")
    drain()
    # What a short write leaves when the truncate that should undo it fails.
    File.write!(path, ~s({"delete":["jo), [:append])
    {:ok, second} = Server.ask(@agent, "again")
    drain()
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)

    # Replay succeeds: the fragment is gone, both jobs are there.
    refute File.read!(path) =~ ~s({"delete":["jo)
    start_supervised!({Server, opts}, restart: :temporary)
    ids = Server.list_jobs() |> Enum.map(& &1["id"]) |> Enum.sort()
    assert ids == Enum.sort([first["id"], second["id"]])
  end

  test "the file store cuts an unterminated tail before put, delete and synced delete", %{
    path: path
  } do
    {:ok, ref} = Server.JobStore.File.init(path: path)

    record = fn id ->
      %{
        "created_by" => "admin",
        "job" => %{
          "id" => id,
          "agent" => "a",
          "status" => "queued",
          "progress" => %{"events" => 0, "tool_calls" => 0},
          "submitted_at" => "2026-01-01T00:00:00Z",
          "finished_at" => nil
        }
      }
    end

    for {write, id} <- [
          {&Server.JobStore.File.put(ref, record.(&1)), "j1"},
          {&Server.JobStore.File.put_durable(ref, record.(&1)), "j2"},
          {&Server.JobStore.File.delete(ref, [&1]), "j1"},
          {&Server.JobStore.File.delete_durable(ref, [&1]), "none"}
        ] do
      File.write!(path, ~s({"put":{"created_by"), [:append])
      assert :ok = write.(id)
    end

    assert {:ok, [%{"job" => %{"id" => "j2"}}]} = Server.JobStore.File.load(ref)
  end

  test "acceptance and settlement wait for the store; a failed acceptance refuses the job", %{
    opts: opts
  } do
    boot(Keyword.merge(opts, job_store: {Broken, test: self()}))

    log =
      capture_log(fn ->
        # A blocked acceptance blocks the submit; a failed one refuses the job.
        refused = Task.async(fn -> Server.submit(@agent, "private") end)
        assert_receive {:saving, writer}, 2000
        assert Task.yield(refused, 200) == nil
        send(writer, :release)
        assert Task.await(refused) == {:error, :job_store_unavailable}
        assert Server.list_jobs() == []
        # Its record is deleted behind the write, in case that write landed.
        # The store has no delete_durable, so it gets delete/2; the failed
        # delete is tried once more.
        assert_receive {:deleted, [id]}, 2000
        assert_receive {:deleted, [^id]}, 2000
        refute_receive {:deleted, _}, 100

        accepted = Task.async(fn -> Server.submit(@agent, "private") end)
        assert_receive {:saving, ^writer}, 2000
        send(writer, :success)
        assert {:ok, id} = Task.await(accepted)

        # The running record stays a plain queued write.
        assert_receive {:saving, ^writer}, 2000
        send(writer, :release)

        # Settlement is written before a waiter hears of it, and a failed
        # settlement write still delivers the outcome.
        assert_receive {:saving, ^writer}, 2000
        waiting = Task.async(fn -> Server.await(id, 5000) end)
        assert Task.yield(waiting, 200) == nil
        send(writer, :release)
        assert {:ok, %{"status" => "completed"}} = Task.await(waiting)
        assert Writer.child_spec([]).shutdown == 30_000
      end)

    assert log =~ "job store write failed"
    refute log =~ "sensitive detail"
    refute log =~ "private"

    assert %{"kind" => "custom", "ok" => false, "failures" => failures, "last_error_at" => ts} =
             Server.monitor()["job_store"]

    assert failures >= 3
    assert {:ok, _, _} = DateTime.from_iso8601(ts)
    refute Map.has_key?(Server.monitor(role: :runner), "job_store")

    # A refused acceptance reads safely to a runner over MCP.
    assert GenAgentServer.PublicError.describe(:job_store_unavailable) =~ "not accepted"
  end

  test "with a file store, acceptance and settlement are on disk when the call returns", %{
    opts: opts,
    path: path
  } do
    boot([personas: %{"reader" => %{"backend" => "fake"}}] ++ opts)
    # Read right after each call returns; the ordering itself is pinned by
    # the blocking-store test above.
    {:ok, id} = Server.submit(@agent, "hi")

    on_disk = fn ->
      path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    end

    assert Enum.any?(on_disk.(), &(&1["put"]["job"]["id"] == id))

    assert {:ok, %{"status" => "completed"}} = Server.await(id, 2000)

    assert Enum.any?(
             on_disk.(),
             &(&1["put"]["job"]["id"] == id and &1["put"]["job"]["status"] == "completed")
           )
  end

  test "a stalled store refuses concurrent submits and a run in time, for good", %{
    opts: opts,
    path: path
  } do
    opts =
      Keyword.merge(opts,
        job_store: {Stalling, path: path},
        job_store_timeout_ms: 500,
        personas: %{"reader" => %{"backend" => "fake"}}
      )

    on_exit(fn -> :persistent_term.erase({Stalling, :stalled}) end)
    boot(opts)
    agents = length(GenAgent.list())
    :persistent_term.put({Stalling, :stalled}, self())
    started = System.monotonic_time(:millisecond)

    tasks = [
      Task.async(fn -> Server.submit(@agent, "one") end),
      Task.async(fn -> Server.submit(@agent, "two") end),
      Task.async(fn -> Server.run("three", persona: "reader") end)
    ]

    capture_log(fn ->
      # Each caller is refused on its own deadline, well inside the call
      # timeout, while the first write is still stuck.
      for t <- tasks, do: assert(Task.await(t, 3000) == {:error, :job_store_unavailable})
      assert System.monotonic_time(:millisecond) - started < 1500
      # Jobs still answers while the store is stuck.
      assert Server.list_jobs() == []
      assert length(GenAgent.list()) == agents

      # The store recovers: the stuck writes land, then their deletes.
      assert_receive {:saving, writer}, 2000
      :persistent_term.erase({Stalling, :stalled})
      send(writer, :go)
      drain()
    end)

    Process.sleep(100)
    assert Server.list_jobs() == []
    assert length(GenAgent.list()) == agents

    # Nothing comes back after a restart.
    stop_supervised!(Server)
    GenAgent.stop(@agent, GenAgentServer.Agents)
    start_supervised!({Server, opts}, restart: :temporary)
    assert Server.list_jobs() == []
  end

  test "a settled job is announced only after its outcome is written", %{
    opts: opts,
    path: path
  } do
    on_exit(fn -> :persistent_term.erase({Stalling, :stalled}) end)
    boot(Keyword.merge(opts, job_store: {Stalling, path: path}, job_store_timeout_ms: 2000))
    {:ok, first} = Server.submit(@agent, "slow:200")
    {:ok, second} = Server.submit(@agent, "hi")
    # Hold the store before either settles.
    :persistent_term.put({Stalling, :stalled}, self())
    waiting = Task.async(fn -> Server.await(second, 5000) end)
    assert_receive {:saving, writer}, 2000
    # The outcome is not visible, and Jobs keeps answering, while it is unwritten.
    assert {:ok, %{"status" => st}} = Server.get_job(first)
    assert st in ["queued", "running"]
    assert Task.yield(waiting, 100) == nil
    :persistent_term.erase({Stalling, :stalled})
    send(writer, :go)
    assert {:ok, %{"status" => "completed"}} = Task.await(waiting)
    assert {:ok, %{"status" => "completed"}} = Server.get_job(first)
  end

  defp stalled(opts, path, ms) do
    on_exit(fn -> :persistent_term.erase({Stalling, :stalled}) end)
    boot(Keyword.merge(opts, job_store: {Stalling, path: path}, job_store_timeout_ms: ms))
  end

  defp stall, do: :persistent_term.put({Stalling, :stalled}, self())

  defp writer_name, do: Module.concat(Server, JobStore.Writer)

  # Release the store without asking Jobs anything (it may be suspended).
  defp release(writer) do
    :persistent_term.erase({Stalling, :stalled})
    send(writer, :go)
  end

  defp unstall(writer) do
    :persistent_term.erase({Stalling, :stalled})
    send(writer, :go)
    drain()
  end

  test "the acceptance deadline is measured from the caller's request", %{opts: opts, path: path} do
    stalled(opts, path, 500)
    stall()
    :sys.suspend(Server.Jobs)
    sent = System.monotonic_time(:millisecond)
    task = Task.async(fn -> Server.submit(@agent, "late") end)
    Process.sleep(400)
    :sys.resume(Server.Jobs)

    capture_log(fn ->
      assert Task.await(task, 3000) == {:error, :job_store_unavailable}
      elapsed = System.monotonic_time(:millisecond) - sent
      assert elapsed >= 450 and elapsed < 900
      # Jobs itself answers while the store is stuck.
      assert %{"queued" => 0} = Server.capacity()
      assert_receive {:saving, writer}, 2000
      unstall(writer)
    end)

    assert Server.list_jobs() == []
  end

  test "an outcome is announced once, when the deadline passes before the write", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 300)
    %{"cursor" => cursor} = Server.job_changes()
    {:ok, id} = Server.submit(@agent, "hi")
    # Running record, then the outcome; hold the store on whichever comes first.
    stall()
    assert_receive {:saving, writer}, 2000
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 3000)

    capture_log(fn -> unstall(writer) end)
    %{"changes" => changes} = Server.job_changes(cursor: cursor, limit: 50)
    assert ["queued", "running", "completed"] == for(c <- changes, c["id"] == id, do: c["status"])
  end

  test "while an outcome write is out, cancels wait for it and the job is no parent", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 5000)
    {:ok, _} = Server.start_agent("child")
    {:ok, parent} = Server.submit(@agent, "slow:200")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(parent)) end)
    stall()
    assert_receive {:saving, writer}, 2000
    # The parent's turn has ended; its outcome write is held.
    Process.sleep(300)

    assert {:error, {:invalid_parent_job, :not_running}} =
             Server.submit("child", "x", parent_job: parent)

    admin = Task.async(fn -> Server.cancel(parent) end)
    runner = Task.async(fn -> Server.cancel(parent, actor: :runner) end)
    assert Task.yield(admin, 100) == nil
    unstall(writer)
    assert {:ok, %{"status" => "completed"}} = Task.await(admin)
    assert {:ok, %{"status" => "completed"}} = Task.await(runner)
  end

  test "a refusal at the deadline frees the delegation slot", %{opts: opts, path: path} do
    stalled(Keyword.put(opts, :max_delegation_children, 1), path, 300)
    {:ok, _} = Server.start_agent("child")
    {:ok, parent} = Server.submit(@agent, "slow:3000")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(parent)) end)
    stall()

    capture_log(fn ->
      assert {:error, :job_store_unavailable} = Server.submit("child", "x", parent_job: parent)
      assert_receive {:saving, writer}, 2000
      unstall(writer)
    end)

    assert {:ok, _} = Server.submit("child", "x", parent_job: parent)
  end

  test "concurrent scoped runs reserve fan-out slots before their durable writes", %{
    opts: opts,
    path: path
  } do
    opts =
      Keyword.merge(opts, max_concurrent: 1, max_delegation_children: 2, personas: %{"p" => %{}})

    stalled(opts, path, 10_000)

    assert {:ok, scope} =
             Server.Scope.new("lead-runner", %{"personas" => ["p"], "session_agent" => @agent})

    Process.register(self(), Server.FakeBackend.TurnObserver)
    assert {:ok, parent} = Server.submit(@agent, "block:fanout")
    assert_receive {:backend_turn_started, "fanout", _}, 2_000
    drain()

    writer = Process.whereis(writer_name())
    assert is_pid(writer)

    accepted =
      try do
        stall()

        runs =
          for _ <- 1..2, do: Task.async(fn -> Server.run("child", persona: "p", scope: scope) end)

        assert_receive {:saving, ^writer}, 2_000
        wait_until(fn -> map_size(:sys.get_state(Server.Jobs).accepting) == 2 end)
        assert Enum.map(Server.list_jobs(), & &1["id"]) == [parent]

        refused =
          for _ <- 1..6, do: Task.async(fn -> Server.run("child", persona: "p", scope: scope) end)

        assert Task.await_many(refused, 3_000) ==
                 List.duplicate({:error, {:delegation_limit, :children, 2}}, 6)

        runs
      after
        release(writer)
      end

    children =
      for {:ok, child} <- Task.await_many(accepted, 5_000) do
        assert {:ok,
                %{
                  "agent" => name,
                  "status" => "queued",
                  "parent_job" => ^parent,
                  "root_job" => ^parent,
                  "depth" => 1
                }} = Server.get_job(child)

        {child, name}
      end

    assert length(children) == 2
    names = Enum.map(Server.list_agents(), & &1["name"])
    assert Enum.sort(names) == Enum.sort([@agent | Enum.map(children, &elem(&1, 1))])

    assert {:ok, _} = Server.cancel(parent)
    assert {:ok, %{"status" => "interrupted"}} = Server.await(parent, 5_000)

    for {child, _} <- children do
      assert {:ok, %{"status" => "completed", "parent_job" => ^parent}} =
               Server.await(child, 5_000)
    end

    wait_until(fn -> Enum.map(Server.list_agents(), & &1["name"]) == [@agent] end)
  end

  test "a Jobs crash with an acceptance write out leaves no lost job", %{opts: opts, path: path} do
    stalled(opts, path, 5000)
    stall()

    capture_log(fn ->
      Task.start(fn -> Server.submit(@agent, "orphan") end)
      assert_receive {:saving, writer}, 2000
      old = Process.whereis(Server.Jobs)
      mon = Process.monitor(old)
      catch_exit(GenServer.call(Server.Jobs, :not_a_request))
      assert_receive {:DOWN, ^mon, _, _, _}, 2000
      unstall(writer)
      await_replacement(old, 1000)
    end)

    assert Server.list_jobs() == []
  end

  # #209: acceptance is decided outside Jobs, so its mailbox cannot delay or
  # overturn the caller's answer.
  test "the durable writer sends submit success before its dispatch notice", %{path: path} do
    name = writer_name()
    start_supervised!({Writer, name: name, store: {Server.JobStore.File, path: path}})
    table = :ets.new(:job_admission, [:public])
    claims = :ets.whereis(Writer.claims(name))
    id = "job_order_fixture"
    job = %{"id" => id, "status" => "queued"}

    private = %{
      created_by: :admin,
      incarnation: nil,
      revision: nil,
      target_ephemeral: false,
      task: false
    }

    reply_ref = make_ref()
    from = {self(), reply_ref}
    {arbiter, claim} = Writer.start_arbiter(claims, id, from, {self(), table}, 5_000)

    # Both recipients are this process so the writer's send order is observable.
    Writer.accept(name, %{
      id: id,
      job: job,
      priv: private,
      from: from,
      row: {id, job, private},
      table: table,
      jobs: self(),
      arbiter: arbiter,
      claim: claim
    })

    first =
      receive do
        {^reply_ref, _} = message -> message
        {:accepted, ^id} = message -> message
      after
        2_000 -> flunk("durable writer sent neither admission message")
      end

    assert first == {reply_ref, {:ok, id}}
    assert_receive {:accepted, ^id}
    assert [{^id, ^job, ^private}] = :ets.lookup(table, id)
  end

  test "a deadline cannot declare refusal after the writer has exited", %{path: path} do
    name = writer_name()
    start_supervised!({Writer, name: name, store: {Server.JobStore.File, path: path}})
    claims = :ets.whereis(Writer.claims(name))
    table = :ets.new(:job_admission, [:public])
    reply_ref = make_ref()
    id = "job_writer_exit_fixture"
    assert :ok = stop_supervised(Writer)

    {old_arbiter, _claim} =
      Writer.start_arbiter(claims, id, {self(), reply_ref}, {self(), table}, 0)

    monitor = Process.monitor(old_arbiter)
    assert_receive {:DOWN, ^monitor, :process, ^old_arbiter, reason}, 2_000
    assert reason in [:normal, :noproc]
    refute_received {^reply_ref, _}
    refute_received {:accept_refused, ^id}
  end

  test "a write that lands in time answers the caller while Jobs is suspended", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 5000)
    stall()
    task = Task.async(fn -> Server.submit(@agent, "hi") end)
    assert_receive {:saving, writer}, 2000
    :sys.suspend(Server.Jobs)

    id =
      try do
        release(writer)
        assert {:ok, id} = Task.await(task, 2000)
        # The row is readable before Jobs has caught up.
        assert {:ok, %{"status" => "queued"}} = Server.get_job(id)
        id
      after
        :sys.resume(Server.Jobs)
      end

    assert {:ok, %{"status" => "completed"}} = Server.await(id, 3000)
  end

  test "the deadline refuses while Jobs is suspended, and the late record is deleted", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 300)
    stall()
    sent = System.monotonic_time(:millisecond)
    task = Task.async(fn -> Server.submit(@agent, "late") end)
    assert_receive {:saving, writer}, 2000
    :sys.suspend(Server.Jobs)

    capture_log(fn ->
      try do
        assert Task.await(task, 2000) == {:error, :job_store_unavailable}
        assert System.monotonic_time(:millisecond) - sent < 900
        table = :ets.whereis(Server.Jobs.table(Server.Jobs))
        assert [{{^table, claim_ref}, :deadline}] = :ets.tab2list(Writer.claims(writer_name()))
        assert is_reference(claim_ref)
        # The write lands after the refusal; the writer deletes it at once.
        release(writer)
      after
        :sys.resume(Server.Jobs)
      end
    end)

    assert Server.list_jobs() == []
    # Reloaded from the store, it does not come back as lost.
    crash_jobs()
    assert Server.list_jobs() == []
    assert :ets.info(GenAgentServer.JobStore.Writer.claims(writer_name()), :size) == 0
    assert :sys.get_state(Server.Jobs).accepting == %{}
  end

  test "a scheduler restart retires abandoned deadline claims on either side of reload", %{
    opts: opts
  } do
    boot(opts)
    writer = Process.whereis(writer_name())
    claims = :ets.whereis(Writer.claims(writer_name()))
    jobs = Process.whereis(Server.Jobs)
    table = :ets.whereis(Server.Jobs.table(Server.Jobs))
    early_reply = make_ref()
    late_reply = make_ref()

    # Start the arbiters without handing either submission to the writer.
    {early_arbiter, early_claim} =
      Writer.start_arbiter(claims, "job_early", {self(), early_reply}, {jobs, table}, 0)

    early_monitor = Process.monitor(early_arbiter)
    assert_receive {^early_reply, {:error, :job_store_unavailable}}, 2_000
    assert_receive {:DOWN, ^early_monitor, :process, ^early_arbiter, reason}, 2_000
    assert reason in [:normal, :noproc]
    assert {:ok, []} = Writer.load(writer_name())
    assert :ets.member(claims, early_claim)

    capture_log(fn -> crash_jobs() end)
    assert Process.whereis(writer_name()) == writer
    assert :ets.info(table) == :undefined
    refute :ets.member(claims, early_claim)

    # Run the late deadline with the original scheduler identity after reload.
    {late_arbiter, _late_claim} =
      Writer.start_arbiter(claims, "job_late", {self(), late_reply}, {jobs, table}, 0)

    late_monitor = Process.monitor(late_arbiter)
    assert_receive {^late_reply, {:error, :job_store_unavailable}}, 2_000
    assert_receive {:DOWN, ^late_monitor, :process, ^late_arbiter, reason}, 2_000
    assert reason in [:normal, :noproc]
    assert :ets.tab2list(claims) == []
    assert Server.list_jobs() == []
  end

  test "the record of a refused acceptance is deleted with a synced delete", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 300)
    on_exit(fn -> :persistent_term.erase({Stalling, :deletes}) end)
    :persistent_term.put({Stalling, :deletes}, self())
    stall()
    task = Task.async(fn -> Server.submit(@agent, "late") end)
    assert_receive {:saving, writer}, 2000

    capture_log(fn ->
      assert Task.await(task, 2000) == {:error, :job_store_unavailable}
      release(writer)
      assert_receive {:delete_durable, [id]}, 2000
      drain()

      # On disk: the put, then the delete, for the same id.
      lines = path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert Enum.any?(lines, &(get_in(&1, ["put", "job", "id"]) == id))
      assert List.last(lines) == %{"delete" => [id]}
    end)

    crash_jobs()
    assert Server.list_jobs() == []
  end

  # #218: the arbiter uses the claims table Jobs captured at start, so
  # an arbiter of an earlier writer leaves nothing in its successor's table.
  test "a writer killed before its acceptance write lands leaves no claim and no lost job", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 500)
    stall()
    caller = Task.async(fn -> catch_exit(Server.submit(@agent, "orphan")) end)
    assert_receive {:saving, writer}, 2000
    old_jobs = Process.whereis(Server.Jobs)

    # The acceptance's deadline process, started for the old writer.
    [arbiter] =
      Enum.filter(Process.list(), fn pid ->
        match?(
          {:current_function, {Writer, :"-start_arbiter/5-fun-0-", _}},
          Process.info(pid, :current_function)
        )
      end)

    arbiter_mon = Process.monitor(arbiter)
    # Held until the replacement writer's table exists, so the claim at its
    # deadline always runs against a name that now means the new table.
    :erlang.suspend_process(arbiter)

    capture_log(fn ->
      :persistent_term.erase({Stalling, :stalled})
      mon = Process.monitor(writer)
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^mon, _, _, _}, 2000

      # The caller gets an answer or an exit, not a hang.
      case Task.await(caller, 3000) do
        {:error, :job_store_unavailable} -> :ok
        {_reason, {GenServer, :call, _}} -> :ok
        other -> flunk("unexpected answer: #{inspect(other)}")
      end

      # Under rest_for_one, Jobs restarts after the writer.
      await_replacement(old_jobs, 1000)
    end)

    # The replacement table exists before the old deadline process runs.
    assert :ets.whereis(Writer.claims(writer_name())) != :undefined
    assert Process.alive?(arbiter)
    refute_received {:DOWN, ^arbiter_mon, _, _, _}
    Process.sleep(600)
    :erlang.resume_process(arbiter)

    # Its deadline (500 ms) has passed: it claims at once. It must use the old
    # writer's table, by id, and so leave nothing in the new one.
    assert_receive {:DOWN, ^arbiter_mon, _, _, _}, 2000

    drain()
    new_writer = Process.whereis(writer_name())
    assert new_writer != writer
    assert :ets.info(Writer.claims(writer_name()), :size) == 0
    assert :sys.get_state(Server.Jobs).accepting == %{}
    assert Server.list_jobs() == []

    # Nothing comes back as lost on another reload either.
    crash_jobs()
    assert Server.list_jobs() == []
  end

  test "a Jobs kill during an acceptance write leaves no lost job", %{opts: opts, path: path} do
    stalled(opts, path, 5000)
    stall()
    caller = Task.async(fn -> catch_exit(Server.submit(@agent, "orphan")) end)
    assert_receive {:saving, writer}, 2000

    capture_log(fn ->
      old = Process.whereis(Server.Jobs)
      mon = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^mon, _, _, _}, 2000
      # The caller saw an exit; the write then lands for a Jobs that is gone.
      assert {:killed, _} = Task.await(caller)
      unstall(writer)
      await_replacement(old, 1000)
    end)

    assert Server.list_jobs() == []
    crash_jobs()
    assert Server.list_jobs() == []
  end

  test "a cancel that reaches Jobs before it hears the writer accepted holds", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 5000)
    assert {:ok, subscription, _} = Server.subscribe_job_changes()
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:gen_agent_server, :job, :started], &__MODULE__.event/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
    stall()
    submitter = Task.async(fn -> Server.submit(@agent, "slow:200") end)
    assert_receive {:saving, writer}, 2000
    [id] = Map.keys(:sys.get_state(Server.Jobs).accepting)
    jobs = Process.whereis(Server.Jobs)
    :sys.suspend(jobs)

    canceller =
      try do
        # The cancel is ahead of the writer's {:accepted} in Jobs' mailbox.
        canceller = Task.async(fn -> Server.cancel(id) end)
        wait_until(fn -> Process.info(jobs, :message_queue_len) |> elem(1) >= 1 end)
        release(writer)
        assert {:ok, ^id} = Task.await(submitter, 2000)
        canceller
      after
        :sys.resume(jobs)
      end

    # The late {:accepted} cannot dispatch the cancelled job.
    assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Task.await(canceller)
    assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.await(id, 2000)
    assert {:ok, %{"status" => "cancelled", "started_at" => nil}} = Server.get_job(id)
    assert_receive {:job_change, ^subscription, %{"id" => ^id, "status" => first}}
    assert first == "queued"
    assert_receive {:job_change, ^subscription, %{"id" => ^id, "status" => next}}
    assert next == "cancelled"
    drain()
    refute_received {:job_change, ^subscription, %{"id" => ^id}}
    refute_received {:started, ^id}

    assert Enum.map(File.stream!(path), &JSON.decode!(&1)["put"]["job"]["status"]) ==
             ~w(queued cancelled)

    assert Process.whereis(Server.Jobs) == jobs
    assert :sys.get_state(jobs).accepting == %{}
    assert :ets.info(GenAgentServer.JobStore.Writer.claims(writer_name()), :size) == 0
  end

  test "a runner cannot cancel an admission before its authorization row exists", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 5000)
    writer = Process.whereis(writer_name())
    assert is_pid(writer)

    {submitter, id} =
      try do
        stall()
        submitter = Task.async(fn -> Server.submit(@agent, "pending admission") end)
        assert_receive {:saving, ^writer}, 2000
        jobs = Process.whereis(Server.Jobs)
        assert [id] = Map.keys(:sys.get_state(jobs).accepting)
        assert {:error, {:unknown_job, ^id}} = Server.get_job(id)
        assert_runner_cancel_denied(jobs, id)
        {submitter, id}
      after
        release(writer)
      end

    assert {:ok, ^id} = Task.await(submitter)
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 2000)
  end

  defp assert_runner_cancel_denied(jobs, id) do
    handler = {Server.Jobs, :handle_call, 3}
    pattern = [{[{:cancel, id}, :_, :_], [], []}]
    session = :trace.session_create(:runner_cancel, self(), [])

    try do
      assert 1 = :trace.function(session, handler, pattern, [:local])
      assert 1 = :trace.process(session, jobs, true, [:call])
      assert {:error, {:unknown_job, ^id}} = Server.cancel(id, actor: :runner)
      trace = :trace.delivered(session, jobs)
      assert_receive {:trace_delivered, ^jobs, ^trace}, 1_000
      refute_received {:trace, ^jobs, :call, {Server.Jobs, :handle_call, [{:cancel, ^id}, _, _]}}
    after
      :trace.session_destroy(session)
    end
  end

  test "a cancel waiting on an outcome write answers by its deadline with the job as it stands",
       %{opts: opts, path: path} do
    stalled(opts, path, 300)
    {:ok, id} = Server.submit(@agent, "slow:200")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(id)) end)
    stall()
    assert_receive {:saving, writer}, 2000

    capture_log(fn ->
      assert {:ok, %{"status" => st}} = Server.cancel(id)
      assert st in ["running", "completed"]
      release(writer)
    end)

    assert {:ok, %{"status" => "completed"}} = Server.await(id, 3000)
  end

  test "a cancel answers by its deadline while the agent does not respond", %{
    opts: opts,
    path: path
  } do
    stalled(opts, path, 300)
    {:ok, id} = Server.submit(@agent, "slow:3000")
    wait_until(fn -> match?({:ok, %{"status" => "running"}}, Server.get_job(id)) end)
    pid = GenAgent.whereis(@agent)
    :sys.suspend(pid)

    try do
      sent = System.monotonic_time(:millisecond)
      assert {:ok, %{"status" => "cancelling"}} = Server.cancel(id)
      elapsed = System.monotonic_time(:millisecond) - sent
      assert elapsed >= 250 and elapsed < 1500
    after
      :sys.resume(pid)
    end

    assert {:ok, %{"status" => st}} = Server.await(id, 5000)
    assert st in ["interrupted", "cancelled", "completed"]
  end

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, tries - 1)
    end
  end

  test "job_store_timeout_ms is checked at start", %{opts: opts} do
    for bad <- [0, 13_000, "1"] do
      assert {:error, _} =
               start_supervised({Server, Keyword.put(opts, :job_store_timeout_ms, bad)})
    end
  end

  test "a run whose acceptance fails disposes of its agent", %{opts: opts} do
    boot(
      Keyword.merge(opts,
        job_store: {Broken, test: self()},
        personas: %{"reader" => %{"backend" => "fake"}}
      )
    )

    before = GenAgent.list() |> length()

    capture_log(fn ->
      task = Task.async(fn -> Server.run("hi", persona: "reader") end)
      assert_receive {:saving, writer}, 2000
      send(writer, :release)
      assert Task.await(task) == {:error, :job_store_unavailable}
    end)

    assert length(GenAgent.list()) == before
  end

  # Answers every save still asked for, so the writer can stop.
  defp answer_saves do
    receive do
      {:saving, writer} ->
        send(writer, :success)
        answer_saves()
    after
      300 -> :ok
    end
  end

  test "a child refused by the store does not use a delegation slot", %{opts: opts} do
    boot(Keyword.merge(opts, job_store: {Broken, test: self()}, max_delegation_children: 1))
    {:ok, _} = Server.start_agent("child")

    parent = Task.async(fn -> Server.submit(@agent, "slow:2000") end)
    assert_receive {:saving, writer}, 2000
    send(writer, :success)
    {:ok, parent_id} = Task.await(parent)
    assert_receive {:saving, ^writer}, 2000
    send(writer, :success)

    capture_log(fn ->
      refused = Task.async(fn -> Server.submit("child", "hi", parent_job: parent_id) end)
      assert_receive {:saving, ^writer}, 2000
      send(writer, :release)
      assert Task.await(refused) == {:error, :job_store_unavailable}
    end)

    accepted = Task.async(fn -> Server.submit("child", "hi", parent_job: parent_id) end)
    assert_receive {:saving, ^writer}, 2000
    send(writer, :success)
    assert {:ok, _} = Task.await(accepted)
    answer_saves()
  end

  test "a waiter registered before settlement hears only after the write", %{opts: opts} do
    boot(Keyword.merge(opts, job_store: {Broken, test: self()}))

    accepted = Task.async(fn -> Server.submit(@agent, "slow:300") end)
    assert_receive {:saving, writer}, 2000
    send(writer, :success)
    {:ok, id} = Task.await(accepted)
    assert_receive {:saving, ^writer}, 2000
    send(writer, :success)

    waiting = Task.async(fn -> Server.await(id, 5000) end)
    assert_receive {:saving, ^writer}, 3000
    assert Task.yield(waiting, 200) == nil
    send(writer, :success)
    assert {:ok, %{"status" => "completed"}} = Task.await(waiting)
    answer_saves()
  end
end
