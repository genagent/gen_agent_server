defmodule GenAgentServer.JobEventsTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server
  alias GenAgentServer.{FakeBackend, Scope}

  @agent "event-journal"

  setup do
    start_supervised!(
      {Server,
       backends: %{"fake" => FakeBackend}, base: %{"backend" => "fake"}, max_concurrent: 1}
    )

    assert {:ok, _} = Server.start_agent(@agent, runner_access: true)
    on_exit(fn -> GenAgent.stop(@agent) end)
    :ok
  end

  test "readers resume independently and receive only safe event fields" do
    {id, _job} = finish("tool", actor: :runner)

    assert {:ok, first} = Server.job_events(id, limit: 1, actor: :runner)

    assert %{"events" => [%{"kind" => "tool_use"} = event], "has_more" => true, "gap" => false} =
             first

    assert Enum.sort(Map.keys(event)) == ["kind", "received_at"]
    assert {:ok, _, 0} = DateTime.from_iso8601(event["received_at"])
    opts = [cursor: first["cursor"], actor: :runner]

    readers = for _ <- 1..2, do: Task.async(fn -> Server.job_events(id, opts) end)
    assert [{:ok, remaining}, {:ok, other}] = Enum.map(readers, &Task.await/1)
    assert remaining == other
    assert %{"status" => "completed", "has_more" => false, "gap" => false} = remaining
    assert Enum.map(remaining["events"], & &1["kind"]) == ["text", "usage", "result"]
    assert Enum.all?(remaining["events"], &(map_size(&1) == 2))

    assert {:ok, %{"events" => [], "has_more" => false, "gap" => false}} =
             Server.job_events(id, cursor: remaining["cursor"])
  end

  test "a slow reader gets a gap and the final result remains available" do
    {id, job} = finish("journal-burst")

    assert {:ok, %{"events" => events, "gap" => true, "has_more" => false} = page} =
             Server.job_events(id, limit: 64)

    assert length(events) == 64
    assert List.last(events)["kind"] == "result"
    [epoch, _] = String.split(page["cursor"], ":")
    assert {:ok, ^page} = Server.job_events(id, cursor: epoch <> ":1", limit: 64)
    assert {:error, :invalid_cursor} = Server.job_events(id, cursor: epoch <> ":999")
    assert {:error, :invalid_cursor} = Server.job_events(id, cursor: "invalid")
    assert {:error, :invalid_limit} = Server.job_events(id, limit: 65)
    assert {:ok, ^job} = Server.get_job(id)
  end

  test "a principal can only read a journal for its own visible job" do
    {admin, _} = finish("tool")
    {plain, _} = finish("tool", actor: :runner)
    assert {:ok, scope} = Scope.new("owner", %{"agents" => [@agent]})
    assert {:ok, other} = Scope.new("other", %{"agents" => [@agent]})
    {owned, _} = finish("tool", scope: scope)

    assert {:ok, %{"events" => [_ | _]}} = Server.job_events(owned, scope: scope)
    assert {:ok, %{"events" => [_ | _]}} = Server.job_events(plain, actor: :runner)

    for {id, opts} <- [
          {admin, [actor: :runner]},
          {admin, [scope: scope]},
          {owned, [actor: :runner]},
          {owned, [scope: other]},
          {plain, [scope: scope]}
        ] do
      assert {:ok, _} = Server.get_job(id, opts)
      assert {:error, {:unknown_job, ^id}} = Server.job_events(id, opts)
    end

    assert {:error, :invalid_actor} = Server.job_events(owned, role: :runner)
  end

  test "a queued job exposes cancellation with an empty journal and expires with other jobs" do
    Process.register(self(), FakeBackend.TurnObserver)
    assert {:ok, blocker} = Server.submit(@agent, "block:journal")
    assert_receive {:backend_turn_started, "journal", _}, 1_000

    assert {:ok, queued} = Server.submit(@agent, "tool")

    assert {:ok, %{"status" => "queued", "events" => [], "cursor" => cursor}} =
             Server.job_events(queued)

    assert {:ok, %{"status" => "cancelled"}} = Server.cancel(queued)

    assert {:ok, %{"status" => "cancelled", "events" => [], "cursor" => ^cursor, "gap" => false}} =
             Server.job_events(queued, cursor: cursor)

    assert {:ok, _} = Server.cancel(blocker)
    assert {:ok, %{"status" => "interrupted"}} = Server.await(blocker, 5_000)
    {completed, _} = finish("tool")
    assert {:ok, %{"events" => [_ | _]}} = Server.job_events(completed)

    table = Server.Jobs.table(Server.Jobs)

    for id <- [queued, completed] do
      [{^id, job, private}] = :ets.lookup(table, id)
      :ets.insert(table, {id, %{job | "finished_at" => "2000-01-01T00:00:00Z"}, private})
    end

    send(Server.Jobs, :sweep)
    assert {:error, {:unknown_job, ^queued}} = Server.job_events(queued)
    assert {:error, {:unknown_job, ^completed}} = Server.job_events(completed)
    refute Map.has_key?(:sys.get_state(Server.Jobs).event_logs, completed)
  end

  defp finish(prompt, opts \\ []) do
    assert {:ok, id} = Server.submit(@agent, prompt, opts)
    assert {:ok, %{"status" => "completed"} = job} = Server.await(id, 5_000)
    {id, job}
  end
end
