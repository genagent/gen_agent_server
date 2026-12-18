defmodule GenAgentServer.RunnerAccessTest do
  use ExUnit.Case, async: false

  @leak "TOP-SECRET-LEAK"

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {GenAgentServer,
       backends: %{
         "fake" => %{module: GenAgentServer.FakeBackend, atom_values: ["mode"]},
         "probe" => %{module: GenAgentServer.FakeProbeBackend},
         "sectag" => %{module: GenAgentServer.FakeSecretTagBackend, atom_values: ["mode"]}
       },
       max_concurrent: 1,
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{
         "tagger" => %{"options" => %{"persona_tag" => "T"}},
         "failing" => %{"backend" => "probe", "options" => %{"env" => %{"FAIL" => @leak}}},
         "failing2" => %{"backend" => "probe", "options" => %{"env" => %{"FAIL2" => @leak}}}
       },
       agents: %{
         "broken" => %{"persona" => "failing", "options" => %{}, "runner_access" => true},
         "broken-closed" => %{"persona" => "failing", "options" => %{}}
       }}
    )

    {:ok, admin} = Snodo.Client.direct(GenAgentServer.MCP.runtime())

    {:ok, runner} =
      Snodo.Client.direct(GenAgentServer.MCP.runtime(), auth: %{role: :runner, subject: "r"})

    {:ok, admin: admin, runner: runner}
  end

  defp call(c, tool, args) do
    {:ok, r} = Snodo.Client.call_tool(c, tool, args, timeout: 30_000)
    {r["isError"], r["structuredContent"] || hd(r["content"])["text"]}
  end

  @tag :tmp_dir
  test "MCP reports a missing cwd while preserving runner privacy", ctx do
    dir = Path.join(ctx.tmp_dir, "private-location")
    File.mkdir!(dir)

    assert {:ok, _} =
             GenAgentServer.start_agent("open",
               runner_access: true,
               options: %{"cwd" => dir}
             )

    File.rmdir!(dir)

    assert {false, %{"cwd_exists" => false} = description} =
             call(ctx.runner, "agent_get", %{"agent" => "open"})

    assert description["effective_options"]["cwd"] == "[redacted]"
    refute inspect(description) =~ dir

    args = %{"agent" => "open", "prompt" => "blocked", "wait_seconds" => 1}

    assert {false,
            %{
              "job" =>
                %{"status" => "failed", "error_info" => %{"kind" => "cwd_missing"}} = admin_job
            }} =
             call(ctx.admin, "submit", args)

    assert {false,
            %{
              "job" =>
                %{"status" => "failed", "error" => "cwd_missing", "error_info" => nil} =
                  runner_job
            }} =
             call(ctx.runner, "submit", args)

    refute inspect(runner_job) =~ dir

    assert {false, %{"job" => projected}} =
             call(ctx.runner, "job_get", %{"job_id" => admin_job["id"]})

    refute Map.has_key?(projected, "error")
    refute Map.has_key?(projected, "error_info")
  end

  test "runners reach only agents with runner_access and their own run agents", ctx do
    {:ok, _} = GenAgentServer.start_agent("open", persona: "tagger", runner_access: true)
    {:ok, _} = GenAgentServer.start_agent("closed", persona: "tagger")
    {:ok, closed_job} = GenAgentServer.ask("closed", "private")

    # Reads list only reachable agents; the others look nonexistent.
    assert {false, %{"agents" => agents}} = call(ctx.runner, "agent_list", %{})
    names = Enum.map(agents, & &1["name"])
    assert "open" in names
    refute "closed" in names
    assert {false, %{"agents" => all}} = call(ctx.admin, "agent_list", %{})
    assert "closed" in Enum.map(all, & &1["name"])

    {true, missing} = call(ctx.runner, "agent_get", %{"agent" => "nonexistent"})
    {true, hidden} = call(ctx.runner, "agent_get", %{"agent" => "closed"})
    assert String.replace(hidden, "closed", "N") == String.replace(missing, "nonexistent", "N")

    assert {false, %{"runner_access" => true}} =
             call(ctx.runner, "agent_get", %{"agent" => "open"})

    # submit, notify and job_cancel: refused for closed agents, same as unknown.
    for {tool, args, unknown_args} <- [
          {"submit", %{"agent" => "closed", "prompt" => "x"},
           %{"agent" => "nonexistent", "prompt" => "x"}},
          {"agent_notify", %{"agent" => "closed", "event" => "x"},
           %{"agent" => "nonexistent", "event" => "x"}},
          {"job_cancel", %{"job_id" => closed_job["id"]}, %{"job_id" => "job_nonexistent"}}
        ] do
      assert {true, msg} = call(ctx.runner, tool, args)
      assert {true, unknown} = call(ctx.runner, tool, unknown_args)

      assert String.replace(msg, ~r/closed|job_[0-9a-f]+/, "N") ==
               String.replace(unknown, ~r/nonexistent|job_nonexistent/, "N")
    end

    assert {false, _} = call(ctx.runner, "submit", %{"agent" => "open", "prompt" => "x"})
    assert {false, _} = call(ctx.runner, "agent_notify", %{"agent" => "open", "event" => "x"})

    # The throwaway agent of a runner's own run is reachable while it runs.
    assert {false, %{"job" => %{"id" => id, "agent" => eph}}} =
             call(ctx.runner, "run", %{
               "prompt" => "slow:300",
               "persona" => "tagger",
               "wait_seconds" => 0
             })

    assert {false, %{"agents" => during}} = call(ctx.runner, "agent_list", %{})
    assert eph in Enum.map(during, & &1["name"])
    assert {false, _} = call(ctx.runner, "job_cancel", %{"job_id" => id})
  end

  test "runner_access is admin-only, validated, persisted and shown", ctx do
    assert {false, _} =
             call(ctx.admin, "agent_start", %{
               "agent" => "x",
               "persona" => "tagger",
               "runner_access" => true
             })

    assert {false, %{"runner_access" => true}} = call(ctx.admin, "agent_get", %{"agent" => "x"})

    assert {false, _} =
             call(ctx.admin, "agent_update", %{"agent" => "x", "runner_access" => false})

    assert {false, %{"runner_access" => false}} = call(ctx.admin, "agent_get", %{"agent" => "x"})

    assert {true, _} =
             call(ctx.runner, "agent_update", %{"agent" => "x", "runner_access" => true})

    assert {:error, {:invalid_option, "runner_access", _}} =
             GenAgentServer.update_agent("x", %{"runner_access" => "yes"})
  end

  test "runners get a stable status for invalid agents and no backend text", ctx do
    assert {false, %{"agents" => agents}} = call(ctx.runner, "agent_list", %{})
    broken = Enum.find(agents, &(&1["name"] == "broken"))
    # Labels are host metadata, not diagnostics; the reason stays admin-only.
    assert broken == %{
             "name" => "broken",
             "state" => "invalid",
             "status" => "invalid",
             "labels" => %{}
           }

    refute Enum.any?(agents, &(&1["name"] == "broken-closed"))

    assert {false, ^broken} = call(ctx.runner, "agent_get", %{"agent" => "broken"}) |> drop_ok()
    assert {true, _} = call(ctx.runner, "agent_get", %{"agent" => "broken-closed"})

    # Admins keep the diagnostics.
    assert {false, %{"reason" => reason}} = call(ctx.admin, "agent_get", %{"agent" => "broken"})
    assert reason

    # A launch failure carries a code, not the backend's text or option values.
    assert {true, msg} = call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "failing"})
    refute msg =~ @leak
    refute msg =~ "cannot start"
    assert msg =~ "could not be started" or msg =~ "backend" or msg =~ "request failed"
  end

  test "a backend {:invalid_option, private, :invalid} never reaches a runner", ctx do
    assert {true, msg} = call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "failing2"})
    refute msg =~ @leak
  end

  test "a backend that fails in start_session after validation does not leak to runners", ctx do
    secret = "PRIVATE-START-VALUE"
    :persistent_term.erase({GenAgentServer.FakeProbeBackend, :calls, secret})

    assert {:ok, _} =
             GenAgentServer.put_persona("late", %{
               "backend" => "probe",
               "options" => %{"env" => %{"FAIL_AT_START" => secret}}
             })

    assert {true, msg} = call(ctx.runner, "run", %{"prompt" => "hi", "persona" => "late"})
    refute msg =~ secret
    assert msg =~ "request_failed" or msg =~ "backend_start_failed" or msg =~ "invalid_options"

    # Admins keep the diagnostics.
    :persistent_term.erase({GenAgentServer.FakeProbeBackend, :calls, secret})
    assert {true, admin_msg} = call(ctx.admin, "run", %{"prompt" => "hi", "persona" => "late"})
    assert admin_msg =~ secret
  end

  test "a queued runner job is invalidated by an update that keeps access enabled", ctx do
    {:ok, _} = GenAgentServer.start_agent("keep", persona: "tagger", runner_access: true)
    {:ok, _} = GenAgentServer.start_agent("hog2", persona: "tagger")
    {:ok, _} = GenAgentServer.submit("hog2", "slow:600")

    assert {false, %{"job" => %{"id" => id}}} =
             call(ctx.runner, "submit", %{"agent" => "keep", "prompt" => "hi"})

    assert {:ok, _} =
             GenAgentServer.update_agent("keep", %{"options" => %{"persona_tag" => "CHANGED"}})

    job =
      Enum.find_value(1..50, fn _ ->
        {:ok, job} = GenAgentServer.get_job(id)
        if job["status"] == "queued", do: Process.sleep(20) && nil, else: job
      end)

    assert job["status"] == "failed"
    assert inspect(job["error"]) =~ "not_permitted"
  end

  test "a persona backend change does not expose an agent's stored secrets", ctx do
    {:ok, _} = GenAgentServer.put_persona("shift", %{"options" => %{}})

    {:ok, _} =
      GenAgentServer.start_agent("shifty",
        persona: "shift",
        runner_access: true,
        options: %{"token_note" => "SECRET-V", "scope" => "read-only"}
      )

    # The persona now resolves to a backend whose schema lacks those options.
    assert {:ok, _} =
             GenAgentServer.put_persona("shift", %{"backend" => "probe", "options" => %{}})

    for role <- [ctx.admin, ctx.runner] do
      {_, body} = call(role, "agent_get", %{"agent" => "shifty"})
      refute inspect(body) =~ "SECRET-V"
    end

    # The running agent is classified by the backend it launched with: its
    # secret stays hidden, its non-secret `scope` stays visible to admins.
    assert {false, %{"options" => opts}} = call(ctx.admin, "agent_get", %{"agent" => "shifty"})
    assert opts["token_note"] == "[redacted]"
    assert opts["scope"] == "read-only"
  end

  test "an option the persona's new backend marks secret is hidden in every projection", ctx do
    {:ok, _} = GenAgentServer.put_persona("inh", %{"options" => %{"persona_tag" => "INHERITED"}})
    {:ok, _} = GenAgentServer.start_agent("inheritor", persona: "inh", runner_access: true)

    # Public on the running backend, so visible for now.
    assert {false, %{"effective_options" => %{"persona_tag" => "INHERITED"}}} =
             call(ctx.admin, "agent_get", %{"agent" => "inheritor"})

    # The persona moves to a backend where the same key is a secret.
    assert {:ok, _} =
             GenAgentServer.put_persona("inh", %{
               "backend" => "sectag",
               "options" => %{"persona_tag" => "INHERITED"}
             })

    for role <- [ctx.admin, ctx.runner] do
      {_, body} = call(role, "agent_get", %{"agent" => "inheritor"})
      refute inspect(body) =~ "INHERITED"
    end

    assert {false, %{"effective_options" => %{"persona_tag" => "[redacted]"}}} =
             call(ctx.admin, "agent_get", %{"agent" => "inheritor"})
  end

  test "persona reads redact keys the persona's backend does not describe", ctx do
    {:ok, _} =
      GenAgentServer.put_persona("odd", %{"options" => %{"token_note" => "SECRET-V"}})

    assert {false, %{"persona" => %{"options" => %{"token_note" => "[redacted]"}}}} =
             call(ctx.admin, "persona_get", %{"persona" => "odd"})
  end

  test "an unresolved sentinel cannot create an agent or a run", ctx do
    assert {:error, {:invalid_option, "token_note", _}} =
             GenAgentServer.start_agent("sent",
               persona: "tagger",
               options: %{"token_note" => "[redacted]"}
             )

    refute Enum.any?(GenAgentServer.list_agents(), &(&1["name"] == "sent"))

    assert {true, msg} =
             call(ctx.admin, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "options" => %{"token_note" => "[redacted]"}
             })

    assert msg =~ "token_note"

    # A runner may not smuggle one in either, and is told only the key.
    assert {true, rmsg} =
             call(ctx.runner, "run", %{
               "prompt" => "hi",
               "persona" => "tagger",
               "options" => %{"persona_tag" => "[redacted]"}
             })

    assert rmsg =~ "persona_tag"
  end

  test "runner_access must be a boolean on every path" do
    {:ok, _} = GenAgentServer.start_agent("b1", persona: "tagger")

    for bad <- [nil, "yes", 1] do
      assert {:error, {:invalid_option, "runner_access", _}} =
               GenAgentServer.update_agent("b1", %{"runner_access" => bad})

      assert {:error, {:invalid_option, "runner_access", _}} =
               GenAgentServer.start_agent("b2", persona: "tagger", runner_access: bad)
    end
  end

  test "a queued runner job is cancelled when access is revoked", ctx do
    {:ok, _} = GenAgentServer.start_agent("rv", persona: "tagger", runner_access: true)
    # The single slot is taken by another agent, so rv's job stays queued.
    {:ok, _} = GenAgentServer.start_agent("hog", persona: "tagger")
    {:ok, _} = GenAgentServer.submit("hog", "slow:600")

    assert {false, %{"job" => %{"id" => id}}} =
             call(ctx.runner, "submit", %{"agent" => "rv", "prompt" => "hi"})

    assert {:ok, _} = GenAgentServer.update_agent("rv", %{"runner_access" => false})

    # The agent update reaches the job table asynchronously.
    job =
      Enum.find_value(1..50, fn _ ->
        {:ok, job} = GenAgentServer.get_job(id)
        if job["status"] == "queued", do: Process.sleep(20) && nil, else: job
      end)

    assert job["status"] == "failed"
    assert inspect(job["error"]) =~ "not_permitted"
  end

  defp drop_ok({err, map}), do: {err, Map.delete(map, "ok")}

  test "a malformed env is an ordinary option error, not a crash" do
    # Only the container shape is validated; entry types are the backend's call.
    for bad <- [17, "x", [:a]] do
      assert {:error, {:invalid_option, :env, _}} =
               GenAgentServer.put_persona("e", %{"options" => %{"env" => bad}})
               |> normalize_error()

      assert {:error, {:invalid_option, :env, _}} =
               GenAgentServer.start_agent("e", options: %{"env" => bad}) |> normalize_error()
    end

    assert {:ok, _} = GenAgentServer.put_persona("ok", %{"options" => %{"env" => %{"A" => "b"}}})

    assert {:ok, _} =
             GenAgentServer.put_persona("ok2", %{"options" => %{"env" => %{"A" => false}}})

    assert Process.alive?(Process.whereis(GenAgentServer.Manager))
  end

  defp normalize_error({:error, {:invalid_option, k, v}}), do: {:error, {:invalid_option, k, v}}
  defp normalize_error(other), do: other
end
