defmodule GenAgentServer.JobLifecycleTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @agent "job-lifecycle"
  @stages [:submitted, :started, :first_event, :finished]

  setup do
    start_supervised!(
      {Server,
       backends: %{"fake" => GenAgentServer.FakeBackend},
       base: %{"backend" => "fake", "options" => %{"persona_tag" => "private-backend-tag"}}}
    )

    assert {:ok, _} = Server.start_agent(@agent)
    on_exit(fn -> GenAgent.stop(@agent) end)

    handler = {__MODULE__, self()}
    events = Enum.map(@stages, &[:gen_agent_server, :job, &1])
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.forward_telemetry/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok
  end

  def forward_telemetry([:gen_agent_server, :job, stage], measurements, metadata, recipient) do
    send(recipient, {stage, measurements, metadata})
  end

  test "first stream event emits safe timing once and progress spans multiple events" do
    assert {:ok, id} = Server.submit(@agent, "session-slow:150", label: "private-label")

    assert {:ok, %{"status" => "completed", "progress" => progress} = job} =
             Server.await(id, 5_000)

    assert_receive {:submitted, _, %{job_id: ^id, status: "queued"}}
    assert_receive {:started, %{duration_ms: started_ms}, %{job_id: ^id, status: "running"}}
    assert_receive {:first_event, measurements, metadata}

    assert %{
             duration_ms: first_ms,
             dispatch_to_first_event_ms: dispatch_ms
           } = measurements

    assert map_size(measurements) == 2
    assert is_integer(first_ms) and first_ms >= started_ms
    assert is_integer(dispatch_ms) and dispatch_ms >= 0 and dispatch_ms <= first_ms

    assert metadata == %{
             job_id: id,
             agent: @agent,
             persona: job["persona"],
             backend: "fake",
             status: "running",
             ephemeral: false
           }

    assert_receive {:finished, %{duration_ms: finished_ms}, %{job_id: ^id, status: "completed"}}
    assert finished_ms >= first_ms
    refute_received {:first_event, _, %{job_id: ^id}}

    assert progress["events"] > 1
    assert {:ok, first, 0} = DateTime.from_iso8601(progress["first_event_at"])
    assert {:ok, last, 0} = DateTime.from_iso8601(progress["last_event_at"])
    assert DateTime.compare(first, last) == :lt
  end

  test "queued cancellation and dispatched interruption can finish with zero stream events" do
    assert {:ok, running} = Server.submit(@agent, "slow:5000")
    assert_receive {:started, _, %{job_id: ^running}}

    assert {:ok, queued} = Server.submit(@agent, "queued")
    assert {:ok, %{"status" => "queued", "progress" => initial}} = Server.get_job(queued)
    assert %{"events" => 0, "first_event_at" => nil, "last_event_at" => nil} = initial

    assert {:ok, %{"status" => "cancelled", "progress" => ^initial}} = Server.cancel(queued)
    assert {:ok, _} = Server.cancel(running)

    assert {:ok, %{"status" => "interrupted", "progress" => ^initial}} =
             Server.await(running, 5_000)

    assert_receive {:finished, _, %{job_id: ^queued, status: "cancelled"}}
    assert_receive {:finished, _, %{job_id: ^running, status: "interrupted"}}
    refute_received {:started, _, %{job_id: ^queued}}
    refute_received {:first_event, _, %{job_id: ^queued}}
    refute_received {:first_event, _, %{job_id: ^running}}
  end

  test "UTF-8 previews and event timestamps survive await, retrieval, list and JSON round trips" do
    ascii = String.duplicate("a", 199)
    exact = String.duplicate("b", 196) <> "🙂"

    for {prompt, preview} <- [
          {ascii <> "🙂 suffix", ascii <> "…"},
          {exact, exact},
          {exact <> " suffix", exact <> "…"}
        ] do
      assert {:ok, id} = Server.submit(@agent, prompt)

      assert {:ok, %{"status" => "completed", "prompt" => ^preview} = job} =
               Server.await(id, 5_000)

      assert job["result"]["text"] =~ prompt
      assert {:ok, ^job} = Server.get_job(id)

      assert job ==
               Enum.find(Server.list_jobs(agent: @agent), &(&1["id"] == id))

      assert job == job |> JSON.encode!() |> JSON.decode!()
    end
  end

  test "MCP job lists keep previews encodable and leave event times to detail reads" do
    {:ok, client} = Snodo.Client.direct(Server.MCP.runtime())
    on_exit(fn -> Snodo.Client.close(client) end)
    {:ok, id} = Server.submit(@agent, String.duplicate("a", 199) <> "🚀")
    {:ok, %{"status" => "completed"}} = Server.await(id, 5_000)

    for tool <- ~w(job_get job_wait job_list) do
      args = if tool == "job_list", do: %{}, else: %{"job_id" => id}

      assert {:ok, %{"isError" => false, "structuredContent" => data} = reply} =
               Snodo.Client.call_tool(client, tool, args)

      assert String.valid?(JSON.encode!(reply))
      job = data["job"] || hd(data["jobs"])
      assert job["prompt"] == String.duplicate("a", 199) <> "…"

      for key <- ~w(first_event_at last_event_at) do
        if tool == "job_list",
          do: refute(Map.has_key?(job["progress"], key)),
          else: assert(is_binary(job["progress"][key]))
      end
    end
  end
end
