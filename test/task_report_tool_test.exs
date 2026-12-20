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
    assert text =~ "with the task_update tool."
  end

  test "the first prompt names the configured report tool" do
    {task, text} = first_prompt(task_report_tool: "tasks_update")
    assert text =~ "This work is task #{task["id"]}"
    assert text =~ "with the tasks_update tool."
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
