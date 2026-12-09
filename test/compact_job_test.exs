defmodule GenAgentServer.CompactJobTest do
  use ExUnit.Case, async: false

  @allowed ~w(id status submitted_at started_at finished_at progress)

  setup do
    start_supervised!(
      {GenAgentServer,
       backends: %{"fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]}},
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{"tagger" => %{"options" => %{"persona_tag" => "T"}}}}
    )

    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    {:ok, _} =
      GenAgentServer.start_agent("secret-agent", persona: "tagger", runner_access: true)

    on_exit(fn ->
      GenAgent.stop("secret-agent")
      Snodo.Client.close(admin)
      Snodo.Client.close(runner)
    end)

    {:ok, admin: admin, runner: runner}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
  end

  defp assert_compact(job) do
    assert Map.keys(job) -- @allowed == []

    if p = job["progress"] do
      assert Map.keys(p) -- ~w(events tool_calls) == []
      assert Enum.all?(Map.values(p), &is_integer/1)
    end

    for leak <- ~w(agent label prompt result error error_info usage session_id cost_usd),
        do: refute(Map.has_key?(job, leak))
  end

  test "Elixir views are compact, opt-in and non-consuming" do
    big = String.duplicate("x", 100_000)
    {:ok, bid} = GenAgentServer.submit("secret-agent", big, label: "LBL")
    {:ok, bfull} = GenAgentServer.await(bid, 5_000)
    # The backend echoes the full prompt, so the stored result is large even
    # though the stored prompt is a short preview.
    assert byte_size(JSON.encode!(bfull)) > 100_000
    assert {:ok, bs} = GenAgentServer.get_job(bid, view: :summary)
    assert byte_size(JSON.encode!(bs)) < 500
    assert bs["started_at"]
    assert_compact(bs)

    {:ok, id} = GenAgentServer.submit("secret-agent", "tool", label: "LBL")
    {:ok, full} = GenAgentServer.await(id, 5_000)
    assert full["agent"] == "secret-agent"

    assert {:ok, ^full} = GenAgentServer.get_job(id, view: :full)
    assert {:ok, ^full} = GenAgentServer.get_job(id, GenAgentServer)
    assert {:ok, ^full} = GenAgentServer.await(id, 1_000, GenAgentServer)
    assert {:ok, s} = GenAgentServer.get_job(id, view: :summary)
    assert_compact(s)
    assert s["status"] == "completed"
    assert s["progress"]["tool_calls"] == 1
    assert s["started_at"]
    assert byte_size(JSON.encode!(s)) < 500

    assert {:ok, ^s} = GenAgentServer.await(id, 1_000, view: :summary)
    assert [^s, ^bs] = GenAgentServer.list_jobs(view: :summary)
    assert [^full, ^bfull] = GenAgentServer.list_jobs()
    assert {:ok, ^full} = GenAgentServer.get_job(id)

    assert {:error, :invalid_view} = GenAgentServer.get_job(id, view: :bogus)
    assert {:error, :invalid_view} = GenAgentServer.await(id, 10, view: "x")

    err = assert_raise ArgumentError, fn -> GenAgentServer.list_jobs(view: :bogus_view) end
    refute err.message =~ "bogus_view"
    assert {:error, {:unknown_job, _}} = GenAgentServer.get_job("nope", view: :summary)
  end

  test "list keeps its limit and ordering under summary" do
    for i <- 1..3, do: {:ok, _} = GenAgentServer.ask("secret-agent", "p#{i}")
    assert [a, b] = GenAgentServer.list_jobs(view: :summary, limit: 2)
    assert a["submitted_at"] >= b["submitted_at"]
    assert_compact(a)
  end

  test "MCP admin summary and non-consuming reads", ctx do
    big = String.duplicate("y", 100_000)
    {:ok, bid} = GenAgentServer.submit("secret-agent", big)
    {:ok, _} = GenAgentServer.await(bid, 5_000)
    {:ok, id} = GenAgentServer.submit("secret-agent", "tool", label: "LBL")
    {:ok, _} = GenAgentServer.await(id, 5_000)

    {false, %{"job" => full}} = call(ctx.admin, "job_get", %{"job_id" => id})
    {false, %{"job" => bfull}} = call(ctx.admin, "job_get", %{"job_id" => bid})
    assert full["result"]["text"]
    assert byte_size(JSON.encode!(bfull)) > 100_000

    assert {false, %{"job" => ^full}} =
             call(ctx.admin, "job_get", %{"job_id" => id, "view" => "full"})

    {:ok, expected} = GenAgentServer.get_job(id, view: :summary)
    {:ok, bexpected} = GenAgentServer.get_job(bid, view: :summary)
    assert expected["started_at"]

    for {tool, extra} <- [{"job_get", %{}}, {"job_wait", %{"wait_seconds" => 1}}] do
      assert {false, %{"job" => ^expected, "ok" => true}} =
               call(ctx.admin, tool, Map.merge(extra, %{"job_id" => id, "view" => "summary"}))

      assert {false, %{"job" => ^bexpected}} =
               call(ctx.admin, tool, Map.merge(extra, %{"job_id" => bid, "view" => "summary"}))
    end

    assert {false, %{"jobs" => [^expected, ^bexpected]}} =
             call(ctx.admin, "job_list", %{"view" => "summary"})

    assert {false, %{"jobs" => [^expected]}} =
             call(ctx.admin, "job_list", %{"view" => "summary", "limit" => 1})

    assert byte_size(JSON.encode!(expected)) < 500

    # Explicit full and the default list keep the existing brief shape.
    for args <- [%{}, %{"view" => "full"}] do
      assert {false, %{"jobs" => [%{"prompt" => _, "label" => "LBL"} = brief, _]}} =
               call(ctx.admin, "job_list", args)

      refute Map.has_key?(brief, "started_at")
      refute Map.has_key?(brief, "result")
    end

    assert {false, %{"job" => ^full}} = call(ctx.admin, "job_get", %{"job_id" => id})
  end

  test "summary job_list enforces its limit bounds", ctx do
    {:ok, _} = GenAgentServer.ask("secret-agent", "hi")

    for limit <- [nil, 0, -1, 201, "5", 1.5] do
      assert {true, msg} = call(ctx.admin, "job_list", %{"view" => "summary", "limit" => limit})
      assert msg =~ "limit"
    end

    for limit <- [1, 200] do
      assert {false, %{"jobs" => [_]}} =
               call(ctx.admin, "job_list", %{"view" => "summary", "limit" => limit})
    end
  end

  test "MCP rejects unknown views and keeps errors", ctx do
    {:ok, id} = GenAgentServer.submit("secret-agent", "hi")
    {:ok, _} = GenAgentServer.await(id, 5_000)

    junk = "SECRET-" <> String.duplicate("z", 5_000)

    for client <- [ctx.admin, ctx.runner],
        {tool, args} <- [
          {"job_get", %{"job_id" => id}},
          {"job_wait", %{"job_id" => id, "wait_seconds" => 0}},
          {"job_list", %{}}
        ],
        view <- [nil, "verbose", junk, 5] do
      assert {true, msg} = call(client, tool, Map.put(args, "view", view))
      assert msg =~ "invalid view"
      refute msg =~ "SECRET"
      assert byte_size(msg) < 200
    end

    assert {true, msg} = call(ctx.admin, "job_get", %{"job_id" => "nope", "view" => "summary"})
    assert msg =~ "nope"
  end

  test "wait validates timeouts and returns a live summary without cancelling", ctx do
    assert {:error, :invalid_view} = GenAgentServer.ask("secret-agent", "ignored", view: :bad)
    assert [] = GenAgentServer.list_jobs()
    pid = GenAgent.whereis("secret-agent")
    :sys.suspend(pid)

    id =
      try do
        {:ok, id} = GenAgentServer.submit("secret-agent", "keep working")
        args = %{"job_id" => id, "view" => "summary"}

        for invalid <- [nil, "0", 0.5] do
          assert {true, msg} = call(ctx.admin, "job_wait", Map.put(args, "wait_seconds", invalid))
          assert msg =~ "wait_seconds"
        end

        assert {false, %{"job" => %{"status" => "running"} = running}} =
                 call(ctx.admin, "job_wait", Map.put(args, "wait_seconds", 0))

        assert_compact(running)
        assert {:ok, ^running} = GenAgentServer.await(id, 5, view: :summary)
        id
      after
        :sys.resume(pid)
      end

    assert {:ok, %{"status" => "completed", "result" => %{"text" => text}}} =
             GenAgentServer.await(id, 5_000)

    assert text =~ "keep working"
  end

  test "runner sees no progress for admin jobs, role projection precedes summary", ctx do
    {:ok, aid} = GenAgentServer.submit("secret-agent", "tool", label: "ADM")
    {:ok, _} = GenAgentServer.await(aid, 5_000)

    {false, %{"job" => rfull}} = call(ctx.runner, "job_get", %{"job_id" => aid})
    refute Map.has_key?(rfull, "progress")

    for {tool, extra} <- [{"job_get", %{}}, {"job_wait", %{"wait_seconds" => 1}}] do
      {false, %{"job" => s}} =
        call(ctx.runner, tool, Map.merge(extra, %{"job_id" => aid, "view" => "summary"}))

      assert_compact(s)
      refute Map.has_key?(s, "progress")
      assert s["status"] == "completed"
    end

    {false, %{"job" => %{"id" => rid}}} =
      call(ctx.runner, "submit", %{
        "agent" => "secret-agent",
        "prompt" => "tool",
        "wait_seconds" => 5
      })

    {false, %{"job" => mine}} =
      call(ctx.runner, "job_get", %{"job_id" => rid, "view" => "summary"})

    assert_compact(mine)
    assert mine["progress"]["tool_calls"] == 1

    {false, %{"jobs" => jobs}} = call(ctx.runner, "job_list", %{"view" => "summary"})
    assert length(jobs) == 2
    Enum.each(jobs, &assert_compact/1)
    refute Map.has_key?(Enum.find(jobs, &(&1["id"] == aid)), "progress")
    assert Enum.all?(jobs, & &1["started_at"])
    assert Enum.find(jobs, &(&1["id"] == rid))["progress"]["events"] > 0

    {false, %{"job" => again}} = call(ctx.runner, "job_get", %{"job_id" => rid})
    assert again["result"]["text"] =~ "tool"
  end
end
