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

  test "after an interrupted start, the first prompt sent by task_message names the tool" do
    {task, _} = first_prompt(task_report_tool: "tasks_update")
    # As an interrupted start leaves it: stopped, no job recorded.
    %{mod: mod, ref: ref} = :sys.get_state(Module.concat(Server, Tasks))
    {:ok, stored} = mod.get(ref, task["id"])
    # The key itself is kept only until a job is recorded.
    refute Map.has_key?(stored, "report_key")
    key = "k-interrupted-0123456789"
    hash = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
    stored = %{stored | "state" => "stopped", "job_id" => nil, "report_key_hash" => hash}
    :ok = mod.commit(ref, Map.put(stored, "report_key", key), [])

    {:ok, %{"route" => "prompt", "job_id" => first}} = Server.task_message(task["id"], "go on")
    {:ok, job} = Server.await(first, 5_000)
    # The fake backend echoes the prompt, then " | history=...".
    assert job["result"]["text"] =~
             "go on\n\n[This work is task #{task["id"]}. Report questions, blockers and outputs with the tasks_update tool, giving task_id \"#{task["id"]}\" and report_key \"#{key}\". Keep the key private: do not repeat it or pass it to other agents.] |"

    # Once that job is recorded, only the hash is kept.
    {:ok, resumed} = mod.get(ref, task["id"])
    refute Map.has_key?(resumed, "report_key")
    assert resumed["report_key_hash"] == hash

    # The key in that prompt is the task's (a key given is checked).
    assert {:ok, _} =
             Server.task_update(task["id"], report_key: key, report: "r")

    # Later messages are sent as given.
    {:ok, %{"route" => "prompt", "job_id" => later}} = Server.task_message(task["id"], "more")
    {:ok, job} = Server.await(later, 5_000)
    assert job["result"]["text"] =~ ~r/^\[none\] more \| history/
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
