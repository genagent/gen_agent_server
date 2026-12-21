defmodule GenAgentServer.OutputContractTest do
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server

  @agent "reporting-worker"
  @schema %{
    "type" => "object",
    "properties" => %{
      "summary" => %{"type" => "string"},
      "evidence" => %{"type" => "array", "items" => %{"type" => "string"}}
    },
    "required" => ["summary", "evidence"],
    "additionalProperties" => false
  }
  @report %{"summary" => "Added a regression", "evidence" => ["test/output_contract_test.exs"]}

  defp contract(source), do: %{"source" => source, "schema" => @schema}

  defp boot(extra \\ []) do
    start_supervised!(
      {Server,
       [
         backends: %{"fake" => %{module: GenAgentServer.FakeBackend}},
         base: %{"backend" => "fake"},
         personas: %{"worker" => %{}}
       ] ++ extra}
    )
  end

  @tag :tmp_dir
  test "native output survives durable reload with the same visibility as job text", %{
    tmp_dir: dir
  } do
    supervisor = boot(job_store: {Server.JobStore.File, path: Path.join(dir, "jobs.jsonl")})
    assert {:ok, _} = Server.start_agent(@agent, runner_access: true)

    assert {:ok, job} =
             Server.ask(@agent, "claude-output:" <> JSON.encode!(@report),
               output_contract: contract("structured_output")
             )

    assert %{"status" => "completed", "result" => result, "id" => id} = job
    assert result["text"] == "The provider's display text."
    assert result["structured"] == @report
    refute Map.has_key?(result, "structured_error")

    assert :ok = Supervisor.terminate_child(supervisor, Server.Jobs)
    assert {:ok, _} = Supervisor.restart_child(supervisor, Server.Jobs)
    assert {:ok, %{"result" => ^result}} = Server.get_job(id)

    assert {:ok, projected} = Server.RunnerView.get_job(id)
    refute Map.has_key?(projected, "result")
    assert {:ok, summary} = Server.get_job(id, view: :summary)
    refute Map.has_key?(summary, "result")
  end

  test "MCP run and submit accept a contract and use only the last Codex message" do
    boot()
    assert {:ok, _} = Server.start_agent(@agent, runner_access: true)

    {:ok, client} =
      Snodo.Client.direct(Server.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    answer = JSON.encode!(@report)

    args = %{
      "prompt" => "codex-output:" <> answer,
      "output_contract" => contract("final_message"),
      "wait_seconds" => 5
    }

    for {tool, target} <- [{"run", %{"persona" => "worker"}}, {"submit", %{"agent" => @agent}}] do
      assert {:ok, %{"structuredContent" => %{"job" => job}}} =
               Snodo.Client.call_tool(client, tool, Map.merge(args, target))

      assert %{"status" => "completed", "result" => %{"structured" => @report, "text" => text}} =
               job

      assert text == "Inspecting the files.\n\n" <> answer
    end
  end

  test "contract failures leave the turn completed without retrying or replacing the text" do
    boot()
    assert {:ok, _} = Server.start_agent(@agent)

    table = GenAgentServer.FakeBackend.table()
    existing_sessions = :ets.select(table, [{{:"$1", :_}, [], [:"$1"]}])

    oversized = Map.put(@report, "summary", String.duplicate("a", 65_536))
    deep = Enum.reduce(1..25, "leaf", fn _, child -> [child] end)
    deep = Map.put(@report, "summary", deep)

    cases = [
      {"structured_output", "claude-output:null", "missing"},
      {"structured_output", "claude-output:" <> JSON.encode!(oversized), "too_large"},
      {"structured_output", "claude-output:" <> JSON.encode!(deep), "too_large"},
      {"final_message", "codex-output:" <> JSON.encode!(oversized), "too_large"},
      {"final_message", "codex-output:some prose", "malformed"},
      {"final_message", ~s(codex-output:{"summary":"done","evidence":[7]}), "schema_mismatch"},
      {"final_message", ~s(codex-output:{"summary":"done"}), "schema_mismatch"},
      {"final_message", "codex-output:" <> JSON.encode!(Map.put(@report, "extra", "x")),
       "schema_mismatch"}
    ]

    for {source, prompt, error} <- cases do
      assert {:ok, %{"status" => "completed", "result" => result, "error" => nil}} =
               Server.ask(@agent, prompt, output_contract: contract(source))

      expected_text =
        case prompt do
          "claude-output:" <> _ -> "The provider's display text."
          "codex-output:" <> answer -> "Inspecting the files.\n\n" <> answer
        end

      assert result["structured_error"] == error
      assert result["text"] == expected_text
      refute Map.has_key?(result, "structured")
    end

    assert {:ok, %{"status" => "completed", "result" => result}} = Server.ask(@agent, "next")
    expected_prompts = Enum.map(cases, &elem(&1, 1)) ++ ["next"]
    session_id = result["session_id"]

    new_sessions = table |> :ets.tab2list() |> Map.new() |> Map.drop(existing_sessions)
    assert new_sessions == %{session_id => expected_prompts}

    refute Map.has_key?(result, "structured_error")
    refute Map.has_key?(result, "structured")
  end

  test "contract configuration errors and failed turns remain distinct" do
    boot()
    assert {:ok, _} = Server.start_agent(@agent)
    valid = contract("final_message")
    invalid = put_in(valid, ["schema", "$ref"], "#/unsupported")

    assert {:error, :invalid_output_contract} =
             Server.submit(@agent, "first", output_contract: invalid)

    assert {:error, :invalid_output_contract} = Server.run("first", output_contract: invalid)
    assert Server.list_jobs() == []
    refute Enum.any?(Server.list_agents(), & &1["ephemeral"])

    assert {:ok, %{"status" => "failed", "result" => nil, "error" => error}} =
             Server.ask(@agent, "fail", output_contract: valid)

    assert error =~ "fake_failure"
  end
end
