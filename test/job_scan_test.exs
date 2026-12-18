defmodule GenAgentServer.JobScanTest do
  use ExUnit.Case, async: false

  alias GenAgentServer.JobView
  alias GenAgentServer.MCP.Tools.JobList

  setup do
    # These rows have no agents behind them; they test the projections, so
    # runners see every job, as with `runner_job_visibility: :all`.
    key = {GenAgentServer, GenAgentServer, :runner_job_visibility}
    :persistent_term.put(key, :all)
    on_exit(fn -> :persistent_term.erase(key) end)
    table = GenAgentServer.Jobs.table(GenAgentServer.Jobs)
    :ets.new(table, [:named_table, :set, :protected])
    %{table: table}
  end

  test "summary lists preserve full list order, filters and limits", %{table: table} do
    insert(table, "a", 1, %{"events" => 1, "tool_calls" => 2}, %{created_by: :admin})
    insert(table, "b", 2, %{"events" => 3, "tool_calls" => "private"}, %{created_by: :runner})
    insert(table, "c", 2, %{"events" => "private", "tool_calls" => 4}, %{})
    insert(table, "d", 3, %{"last_activity" => "private"}, %{created_by: :admin})

    for opts <- [
          [],
          [agent: "$1", status: "running", limit: 1],
          [agent: "$1", limit: -2],
          [status: "completed", limit: 10],
          [status: "missing"],
          [agent: false],
          [agent: :"$1"],
          [agent: :_],
          [agent: {:is_integer, :"$1"}],
          [limit: 0]
        ] do
      expected = opts |> GenAgentServer.list_jobs() |> Enum.map(&JobView.summary/1)
      assert GenAgentServer.list_jobs([view: "summary"] ++ opts) == expected
    end

    assert {:ok, job} = GenAgentServer.get_job("b")
    assert GenAgentServer.get_job("b", view: :summary) == {:ok, JobView.summary(job)}

    assert GenAgentServer.get_job("expired", view: :summary) ==
             {:error, {:unknown_job, "expired"}}
  end

  test "MCP summary visibility follows stored ownership and authenticated context", %{
    table: table
  } do
    insert(table, "admin", 3, %{"events" => 1}, %{created_by: :admin})
    insert(table, "runner", 2, %{"tool_calls" => 2}, %{created_by: :runner})
    insert(table, "unknown", 1, %{"events" => 3}, %{})

    [admin, runner, unknown] = GenAgentServer.list_jobs(view: :summary)
    args = %{"view" => "summary", "agent" => "$1", "limit" => 3, "role" => "admin"}

    assert {:ok, %{"jobs" => [^admin, ^runner, ^unknown]}} = JobList.call(args, %{})

    assert {:ok, %{"jobs" => actual}} = JobList.call(args, %{auth: %{role: :runner}})
    assert actual == [Map.delete(admin, "progress"), runner, Map.delete(unknown, "progress")]

    :ets.delete(table, "runner")
    insert(table, "runner", 2, %{"tool_calls" => 100}, %{created_by: :admin})
    assert {:ok, %{"jobs" => actual}} = JobList.call(args, %{auth: %{role: :runner}})
    refute Enum.any?(actual, &Map.has_key?(&1, "progress"))
  end

  test "summary reads fit on a small process heap with large stored jobs", %{table: table} do
    # Large lists occupy process heap words even when their items are immediate values.
    heavy = List.duplicate(42, 300_000)

    for {id, time, owner} <- [{"admin", 1, :admin}, {"runner", 2, :runner}] do
      insert(
        table,
        id,
        time,
        %{"events" => 2, "tool_calls" => 3, "last_activity" => heavy},
        %{created_by: owner, prompt: heavy},
        %{"result" => heavy, "usage" => %{"details" => heavy}}
      )
    end

    assert {:ok, [public]} =
             on_small_heap(fn -> GenAgentServer.list_jobs(view: :summary, limit: 1) end)

    assert public["progress"] == %{"events" => 2, "tool_calls" => 3}

    assert {:ok, {:ok, ^public}} =
             on_small_heap(fn -> GenAgentServer.get_job("runner", view: :summary) end)

    assert {:ok, {:ok, %{"jobs" => [runner, admin]}}} =
             on_small_heap(fn ->
               JobList.call(%{"view" => "summary"}, %{auth: %{role: :runner}})
             end)

    assert runner == public
    refute Map.has_key?(admin, "progress")
    assert {:exit, :killed} = on_small_heap(fn -> GenAgentServer.list_jobs(limit: 1) end)
  end

  defp on_small_heap(fun) do
    parent = self()
    result = make_ref()

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          value = fun.()
          :erlang.garbage_collect()
          send(parent, {result, value})
        end,
        [:monitor, {:max_heap_size, %{size: 20_000, kill: true, error_logger: false}}]
      )

    receive do
      {^result, value} ->
        Process.demonitor(monitor, [:flush])
        {:ok, value}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:exit, reason}
    after
      5_000 -> flunk("bounded-heap read timed out")
    end
  end

  defp insert(table, id, time, progress, private, extra \\ %{}) do
    job = %{
      "id" => id,
      "agent" => "$1",
      "status" => if(time == 3, do: "completed", else: "running"),
      "submitted_at" => time,
      "started_at" => time + 1,
      "finished_at" => if(time == 3, do: time + 2),
      "progress" => progress
    }

    :ets.insert(table, {id, Map.merge(job, extra), private})
  end
end
