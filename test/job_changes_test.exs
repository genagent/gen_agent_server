defmodule GenAgentServer.JobChangesTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @opts [server: __MODULE__]
  @agent "job-changes-test"

  setup context do
    supervisor =
      start_supervised!(
        {Server,
         name: __MODULE__,
         store: {Server.Store.Memory, []},
         backends: %{"fake" => Server.FakeBackend},
         base: %{"backend" => "fake", "options" => %{}},
         max_concurrent: Map.get(context, :max_concurrent, 1)}
      )

    assert {:ok, _} = Server.start_agent(@agent, @opts)
    on_exit(fn -> GenAgent.stop(@agent) end)

    %{supervisor: supervisor}
  end

  test "pages admission, dispatch and outcomes without repeating transitions" do
    assert %{"snapshot" => snapshot, "cursor" => cursor} = Server.job_changes(@opts)
    assert snapshot == Server.monitor(@opts)

    completed = submit("private prompt")
    assert {:ok, %{"status" => "completed"}} = Server.await(completed, 5_000, @opts)

    failed = submit("fail")
    assert {:ok, %{"status" => "failed"}} = Server.await(failed, 5_000, @opts)

    running = submit("slow:15000")
    first = submit("first queued")
    second = submit("second queued")
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(first, @opts)
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(second, @opts)
    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(second, @opts)

    assert %{"changes" => changes, "cursor" => next, "has_more" => true} = page(cursor, 9)

    assert changes == [
             change(completed, "queued"),
             change(completed, "running"),
             change(completed, "completed"),
             change(failed, "queued"),
             change(failed, "running"),
             change(failed, "failed"),
             change(running, "queued"),
             change(running, "running"),
             change(first, "queued")
           ]

    assert %{"changes" => [queued], "cursor" => next, "has_more" => true} = page(next, 1)
    assert queued == change(second, "queued")

    assert %{"changes" => cancellations, "cursor" => last, "has_more" => false} = page(next, 2)
    assert cancellations == [change(first, "cancelled"), change(second, "cancelled")]
    assert page(last) == %{"changes" => [], "cursor" => last, "has_more" => false}

    assert %{"snapshot" => %{"active_jobs" => [%{"id" => ^running}]}, "cursor" => ^last} =
             Server.job_changes(@opts)
  end

  @tag max_concurrent: 0
  test "retention accepts the exact boundary and resets an overrun cursor" do
    %{"cursor" => stale} = Server.job_changes(@opts)
    first = submit("first")
    %{"cursor" => boundary} = Server.job_changes(@opts)
    retained = for _ <- 1..256, do: submit("queued")

    assert %{"snapshot" => %{"queued" => 257}, "cursor" => latest, "resync_required" => true} =
             reset = page(stale)

    refute Map.has_key?(reset, "changes")
    refute latest == boundary

    assert %{"changes" => changes, "has_more" => true} = page(boundary, 50)
    assert changes == Enum.map(Enum.take(retained, 50), &change(&1, "queued"))
    refute change(first, "queued") in changes
    assert page(latest)["changes"] == []
  end

  test "a Jobs restart requires a fresh snapshot", %{supervisor: supervisor} do
    %{"cursor" => before_restart} = Server.job_changes(@opts)
    assert :ok = Supervisor.terminate_child(supervisor, Server.Jobs)
    assert {:ok, _} = Supervisor.restart_child(supervisor, Server.Jobs)

    assert %{"resync_required" => true, "snapshot" => %{"scope" => "admin"}, "cursor" => cursor} =
             reset = page(before_restart)

    refute Map.has_key?(reset, "changes")
    refute cursor == before_restart
    assert page(cursor) == %{"changes" => [], "cursor" => cursor, "has_more" => false}
  end

  test "rejects invalid limits, roles and malformed or future cursors" do
    %{"cursor" => cursor} = Server.job_changes(@opts)
    [epoch, "0"] = String.split(cursor, ":")

    for invalid <- [nil, 0, 51, "10", 1.0] do
      assert {:error, :invalid_limit} = Server.job_changes(@opts ++ [limit: invalid])
    end

    assert {:error, :invalid_role} = Server.job_changes(@opts ++ [role: :runner])

    for invalid <- [
          nil,
          1,
          "",
          "junk",
          epoch <> ":1",
          epoch <> ":00",
          epoch <> ":-1",
          epoch <> ":" <> String.duplicate("9", 1_000)
        ] do
      assert {:error, :invalid_cursor} = page(invalid)
    end
  end

  test "MCP uses trusted roles for snapshots and pages" do
    previous = Server.MCP.instance()
    Server.MCP.put_instance(__MODULE__)
    on_exit(fn -> Server.MCP.put_instance(previous) end)

    assert {:ok, admin} = Snodo.Client.direct(Server.MCP.runtime())

    assert {:ok, runner} =
             Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    on_exit(fn ->
      Snodo.Client.close(runner)
      Snodo.Client.close(admin)
    end)

    assert {:ok,
            %{
              "isError" => false,
              "structuredContent" => %{"cursor" => cursor, "snapshot" => %{"scope" => "admin"}}
            }} = Snodo.Client.call_tool(admin, "job_changes", %{})

    id = submit("private prompt")
    assert {:ok, %{"status" => "completed"}} = Server.await(id, 5_000, @opts)

    assert {:ok, %{"isError" => false, "structuredContent" => result}} =
             Snodo.Client.call_tool(admin, "job_changes", %{"cursor" => cursor, "limit" => 1})

    assert result == page(cursor, 1)
    assert result["changes"] == [change(id, "queued")]

    for args <- [%{}, %{"cursor" => cursor, "role" => "admin"}] do
      assert {:ok, %{"isError" => true} = denied} =
               Snodo.Client.call_tool(runner, "job_changes", args)

      refute JSON.encode!(denied) =~ id
      refute JSON.encode!(denied) =~ cursor
    end
  end

  defp submit(prompt) do
    assert {:ok, id} = Server.submit(@agent, prompt, @opts)
    id
  end

  defp page(cursor, limit \\ 10), do: Server.job_changes(@opts ++ [cursor: cursor, limit: limit])
  defp change(id, status), do: %{"id" => id, "status" => status}
end
