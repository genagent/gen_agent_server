defmodule GenAgentServer.ScopeApiTest do
  # Every public function of GenAgentServer that takes options, called with
  # `scope:` alone (no actor, no role). Each either applies the scope, refuses
  # it with `scope_unsupported`, or answers the same whoever calls (it reads
  # no role). None may run as admin. A function added without a case here
  # fails the coverage test.
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server
  alias GenAgentServer.Scope

  # Not part of the request API: process plumbing.
  @plumbing [:child_spec, :start_link, :init]

  setup do
    for {n, _} <- GenAgent.list(), do: GenAgent.stop(n)

    start_supervised!(
      {Server,
       backends: %{"fake" => GenAgentServer.FakeBackend},
       base: %{"backend" => "fake", "options" => %{}},
       personas: %{"worker" => %{"options" => %{}}},
       task_store: {Server.TaskStore.Memory, []}}
    )

    {:ok, _} = Server.start_agent("outside", persona: "worker", runner_access: true)
    {:ok, job} = Server.submit("outside", "admin work")
    {:ok, _} = Server.await(job, 5_000)
    {:ok, task} = Server.task_start("t", "x", persona: "worker", runner_access: true)
    {:ok, _} = Server.await(task["job_id"], 5_000)
    {:ok, scope} = Scope.new("p", %{"agents" => ["inside"]})

    %{job: job, task: task["id"], scope: scope}
  end

  defp cases(%{job: job, task: task}) do
    unsupported = fn name -> {:unsupported, name} end

    %{
      # Applies the scope: the admin answer would differ.
      list_personas: {:scoped, &Server.list_personas(&1), &(&1 == %{})},
      get_persona:
        {:scoped, &Server.get_persona("worker", &1), &match?({:error, {:unknown_persona, _}}, &1)},
      get_agent:
        {:scoped, &Server.get_agent("outside", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      list_agents: {:scoped, &Server.list_agents(&1), &(&1 == [])},
      notify:
        {:scoped, &Server.notify("outside", "e", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      submit:
        {:scoped, &Server.submit("outside", "p", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      ask: {:scoped, &Server.ask("outside", "p", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      run: {:scoped, &Server.run("p", [persona: "worker"] ++ &1), &match?({:error, _}, &1)},
      await: {:scoped, &Server.await(job, 1_000, &1), &match?({:error, {:unknown_job, _}}, &1)},
      get_job: {:scoped, &Server.get_job(job, &1), &match?({:error, {:unknown_job, _}}, &1)},
      list_jobs: {:scoped, &Server.list_jobs(&1), &(&1 == [])},
      list_job_summaries: {:scoped, &Server.list_job_summaries(&1, :runner), &(&1 == [])},
      job_labels_visible?: {:scoped, &Server.job_labels_visible?(job, &1), &(&1 == false)},
      cancel: {:scoped, &Server.cancel(job, &1), &match?({:error, {:unknown_job, _}}, &1)},
      task_update:
        {:scoped, &Server.task_update(task, [report: "r"] ++ &1),
         &match?({:error, {:unknown_task, _}}, &1)},

      # Not scope-aware yet: refused.
      backends: {unsupported.("backends"), &Server.backends(&1)},
      backend_spec: {unsupported.("backend_spec"), &Server.backend_spec("fake", &1)},
      put_persona: {unsupported.("put_persona"), &Server.put_persona("w2", %{}, &1)},
      delete_persona: {unsupported.("delete_persona"), &Server.delete_persona("worker", &1)},
      start_agent: {unsupported.("start_agent"), &Server.start_agent("new", &1)},
      update_agent: {unsupported.("update_agent"), &Server.update_agent("outside", %{}, &1)},
      stop_agent: {unsupported.("stop_agent"), &Server.stop_agent("outside", &1)},
      delete_agent: {unsupported.("delete_agent"), &Server.delete_agent("outside", &1)},
      message: {unsupported.("agent_message"), &Server.message("outside", "m", &1)},
      hook_event: {unsupported.("hook_event"), &Server.hook_event("outside", %{}, &1)},
      capacity: {unsupported.("capacity"), &Server.capacity(&1)},
      monitor: {unsupported.("monitor"), &Server.monitor(&1)},
      usage: {unsupported.("usage"), &Server.usage(&1)},
      job_changes: {unsupported.("job_changes"), &Server.job_changes(&1)},
      subscribe_job_changes:
        {unsupported.("subscribe_job_changes"), &Server.subscribe_job_changes(&1)},
      unsubscribe_job_changes:
        {unsupported.("unsubscribe_job_changes"), &Server.unsubscribe_job_changes(make_ref(), &1)},
      task_start: {unsupported.("task_start"), &Server.task_start("t", "p", &1)},
      task_get: {unsupported.("task_get"), &Server.task_get(task, &1)},
      task_list: {unsupported.("task_list"), &Server.task_list(&1)},
      task_message: {unsupported.("task_message"), &Server.task_message(task, "m", &1)},
      task_stop: {unsupported.("task_stop"), &Server.task_stop(task, &1)},
      task_close: {unsupported.("task_close"), &Server.task_close(task, "done", &1)},
      task_changes: {unsupported.("task_changes"), &Server.task_changes(&1)},

      # Read no role: the same answer with or without a scope.
      # (job_record, job_private and their wrappers return raw job data and
      # refuse any scope instead.)
      agent_incarnation: {:same, &Server.agent_incarnation("outside", &1)},
      runner_incarnations: {:same, &Server.runner_incarnations(&1)},
      scope_incarnations: {:same, &Server.scope_incarnations(elem(Scope.new("q", %{}), 1), &1)},
      job_record: {:raises, &Server.job_record(job, &1)},
      job_hidden_from_runners?: {:same, &Server.job_hidden_from_runners?(job, &1)},
      runner_reach: {:same, &Server.runner_reach(&1)},
      job_created_by: {:raises, &Server.job_created_by(job, &1)},
      job_error_code: {:raises, &Server.job_error_code(job, &1)},
      job_private: {:raises, &Server.job_private(job, :created_by, &1)},
      job_visible_to_scope?:
        {:same, &Server.job_visible_to_scope?(job, elem(Scope.new("q", %{}), 1), &1)}
    }
  end

  test "every public function taking options has a case", ctx do
    names =
      Server.__info__(:functions)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Kernel.--(@plumbing)

    missing = names -- Map.keys(cases(ctx))
    assert missing == [], "no scope case for #{inspect(missing)}"
  end

  test "with scope: alone, no function runs as admin", %{scope: scope} = ctx do
    for {name, c} <- cases(ctx) do
      case c do
        {:scoped, call, applied?} ->
          result = call.(scope: scope)
          assert applied?.(result), "#{name} did not apply the scope: #{inspect(result)}"

        {{:unsupported, tool}, call} ->
          assert call.(scope: scope) == {:error, {:scope_unsupported, tool}}, "#{name}"

        {:same, call} ->
          assert call.(scope: scope) == call.([]), "#{name}"

        {:raises, call} ->
          assert_raise ArgumentError, ~r/scope/, fn -> call.(scope: scope) end
      end
    end
  end

  test "a scope that is not a Scope struct is refused everywhere", ctx do
    for {name, c} <- cases(ctx) do
      call = elem(c, 1)

      raised =
        try do
          call.(scope: %{"agents" => ["outside"]})
          false
        rescue
          e in ArgumentError -> e.message =~ "scope"
        end

      assert raised, "#{name} accepted a malformed scope"
    end
  end
end
