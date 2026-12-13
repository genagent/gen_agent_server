defmodule GenAgentServer.JobStoreReloadTest do
  use ExUnit.Case, async: true

  alias GenAgentServer, as: Server

  @tag :tmp_dir
  test "a reload waiting on the writer survives the former ten-second timeout", %{tmp_dir: dir} do
    store = {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")}
    server = start_supervised!({Server, name: __MODULE__, job_store: store})
    writer = Module.concat(__MODULE__, JobStore.Writer)

    :ok = Supervisor.terminate_child(server, Server.Jobs)
    :ok = :sys.suspend(writer)

    restart = Task.async(fn -> Supervisor.restart_child(server, Server.Jobs) end)

    try do
      # The same restart must stay pending until the writer can serve the load.
      assert Task.yield(restart, 11_000) == nil
    after
      :ok = :sys.resume(writer)
    end

    assert {:ok, _} = Task.await(restart)
    assert Server.monitor(server: __MODULE__)["job_store"]["ok"]
  end
end
