defmodule GenAgentServer.TaskReportToolTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  defp opts(extra) do
    [
      backends: %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}},
      base: %{"backend" => "fake", "options" => %{}},
      personas: %{"worker" => %{"options" => %{}}},
      task_store: {Server.TaskStore.Memory, []}
    ] ++ extra
  end

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)
    :ok
  end

  defp first_prompt(extra) do
    start_supervised!({Server, opts(extra)})
    {:ok, task} = Server.task_start("t", "do it", persona: "worker")
    {:ok, job} = Server.await(task["job_id"], 5_000)
    {task, job["result"]["text"]}
  end

  test "the first prompt names task_update by default" do
    {task, text} = first_prompt([])
    assert text =~ "This work is task #{task["id"]}"

    assert text =~
             ~r/with the task_update tool, giving task_id "#{task["id"]}" and report_key "[\w-]{24}"\. Keep the key private: do not repeat it or pass it to other agents\.\]/
  end

  test "the first prompt names the configured report tool" do
    {task, text} = first_prompt(task_report_tool: "tasks_update")
    assert text =~ "This work is task #{task["id"]}"
    assert text =~ "with the tasks_update tool, giving task_id"
    refute text =~ "task_update tool"

    # The server's own tool keeps its name and still writes the report.
    {:ok, client} = Snodo.Client.direct(GenAgentServer.MCP.runtime())
    on_exit(fn -> Snodo.Client.close(client) end)

    assert {:ok, %{"isError" => false}} =
             Snodo.Client.call_tool(client, "task_update", %{
               "task_id" => task["id"],
               "report" => "done"
             })
  end

  test "after an interrupted start, the first prompt sent by task_message carries a new key" do
    {task, first_text} = first_prompt(task_report_tool: "tasks_update")
    [_, old_key] = Regex.run(~r/report_key "([^"]+)"/, first_text)
    # As an interrupted start leaves it: stopped, no job recorded.
    %{mod: mod, ref: ref} = :sys.get_state(Module.concat(Server, Tasks))
    {:ok, stored} = mod.get(ref, task["id"])
    # Only the hash is stored, from the first write.
    refute inspect(stored) =~ old_key
    :ok = mod.commit(ref, %{stored | "state" => "stopped", "job_id" => nil}, [])

    {:ok, %{"route" => "prompt", "job_id" => first}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(first, 5_000)
    # The fake backend echoes the prompt, then " | history=...".
    [_, key] =
      Regex.run(
        ~r/^\[none\] go on\n\n\[This work is task #{task["id"]}\. Report questions, blockers and outputs with the tasks_update tool, giving task_id "#{task["id"]}" and report_key "([\w-]{24})"\. Keep the key private: do not repeat it or pass it to other agents\.\] \|/,
        job["result"]["text"]
      )

    # The key itself is not kept, so the retry carries a new one, replacing
    # the stored hash: the old key no longer matches.
    assert key != old_key
    {:ok, resumed} = mod.get(ref, task["id"])
    assert resumed["report_key_hash"] == GenAgentServer.Tasks.key_hash(key)
    assert resumed["key_job"] == first

    assert {:error, {:unknown_task, _}} =
             Server.task_update(task["id"], report_key: old_key, report: "no")

    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "r")

    # Later messages are sent as given.
    {:ok, %{"route" => "prompt", "job_id" => later}} = Server.task_message(task["id"], "more")
    {:ok, job} = Server.await(later, 5_000)
    assert job["result"]["text"] =~ ~r/^\[none\] more \| history/
  end

  test "a first prompt whose job ended before it ran is sent again with a new key" do
    {task, first_text} = first_prompt([])
    [_, old_key] = Regex.run(~r/report_key "([^"]+)"/, first_text)
    %{mod: mod, ref: ref} = :sys.get_state(Module.concat(Server, Tasks))

    # A job that never started: queued behind another, then cancelled.
    {:ok, _} = Server.start_agent("other", persona: "worker")
    {:ok, busy} = Server.submit("other", "slow:1000")
    {:ok, never} = Server.submit("other", "never")
    {:ok, _} = Server.cancel(never)
    {:ok, %{"started_at" => nil}} = Server.await(never, 5_000)
    {:ok, _} = Server.await(busy, 5_000)

    assert {:ok, %{"state" => "ready_for_review"}} = Server.task_get(task["id"])
    {:ok, stored} = mod.get(ref, task["id"])
    # The task's own first job ran, and that was recorded when it settled.
    assert stored["key_delivered"] == true
    # As if the job carrying the key had been this one, read from the job.
    :ok = mod.commit(ref, stored |> Map.put("key_job", never) |> Map.delete("key_delivered"), [])

    {:ok, %{"job_id" => next}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(next, 5_000)
    [_, key] = Regex.run(~r/report_key "([^"]+)"/, job["result"]["text"])
    assert key != old_key
    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "r")

    # Recorded as not started when it settled: sent again even once the job
    # itself is gone (swept).
    {:ok, stored} = mod.get(ref, task["id"])

    :ok =
      mod.commit(ref, %{stored | "key_job" => "job_swept"} |> Map.put("key_delivered", false), [])

    {:ok, %{"job_id" => again}} = Server.task_message(task["id"], "and on")
    {:ok, job} = Server.await(again, 5_000)
    [_, newer] = Regex.run(~r/report_key "([^"]+)"/, job["result"]["text"])
    assert newer != key

    assert {:ok, %{"state" => "ready_for_review"}} = Server.task_get(task["id"])

    assert {:ok, %{"key_job" => ^again, "settled_job" => ^again, "key_delivered" => true}} =
             mod.get(ref, task["id"])
  end

  test "a task stopped before its first job started gets a new key, even once the job is swept" do
    start_supervised!({Server, opts(max_concurrent: 1, job_ttl_ms: 0)})
    {:ok, _} = Server.start_agent("other", persona: "worker")
    {:ok, busy} = Server.submit("other", "slow:500")
    {:ok, task} = Server.task_start("t", "do it", persona: "worker")
    {:ok, _} = Server.task_stop(task["id"])
    {:ok, %{"started_at" => nil}} = Server.await(task["job_id"], 5_000)
    {:ok, _} = Server.await(busy, 5_000)

    send(Process.whereis(Server.Jobs), :sweep)
    Process.sleep(50)
    assert {:error, {:unknown_job, _}} = Server.get_job(task["job_id"])

    {:ok, %{"job_id" => next}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(next, 5_000)
    assert [_, key] = Regex.run(~r/report_key "([\w-]{24})"/, job["result"]["text"])
    assert {:ok, _} = Server.task_update(task["id"], report_key: key, report: "r")
  end

  test "a task whose key job started gets no new key after the job is swept" do
    start_supervised!({Server, opts(job_ttl_ms: 0)})
    {:ok, task} = Server.task_start("t", "slow:300", persona: "worker")
    Process.sleep(100)
    {:ok, _} = Server.task_stop(task["id"])
    {:ok, %{"started_at" => started}} = Server.await(task["job_id"], 5_000)
    assert started
    send(Process.whereis(Server.Jobs), :sweep)
    Process.sleep(50)

    {:ok, %{"job_id" => next}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(next, 5_000)
    assert job["result"]["text"] =~ ~r/^\[none\] go on \|/
  end

  test "an invalid report tool name is refused at start" do
    Process.flag(:trap_exit, true)

    for bad <- [
          "",
          "has space",
          String.duplicate("x", 65),
          :task_update,
          nil,
          "tool;rm",
          "task_update\n",
          "a\nb",
          "x]"
        ] do
      assert {:error, {%ArgumentError{message: message}, _}} =
               Server.start_link(opts(task_report_tool: bad))

      assert message =~ "invalid :task_report_tool"
    end
  end
end
