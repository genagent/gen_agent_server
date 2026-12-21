defmodule GenAgentServer.ScopeApiTest do
  # Every public function of GenAgentServer that takes options, called with
  # `scope:` alone (no actor, no role). Each either applies the scope, refuses
  # it with `scope_unsupported`, or answers the same whoever calls (it reads
  # no role). None may run as admin. Each explicit arity needs its own case.
  use ExUnit.Case, async: false

  alias GenAgentServer, as: Server
  alias GenAgentServer.Scope

  # Not part of the request API: process plumbing.
  @plumbing [child_spec: 1, start_link: 1, init: 1]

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
      {:list_personas, 1} => {:scoped, &Server.list_personas(&1), &(&1 == %{})},
      {:get_persona, 2} =>
        {:scoped, &Server.get_persona("worker", &1), &match?({:error, {:unknown_persona, _}}, &1)},
      {:get_agent, 2} =>
        {:scoped, &Server.get_agent("outside", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      {:list_agents, 1} => {:scoped, &Server.list_agents(&1), &(&1 == [])},
      {:notify, 3} =>
        {:scoped, &Server.notify("outside", "e", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      {:submit, 3} =>
        {:scoped, &Server.submit("outside", "p", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      {:ask, 3} =>
        {:scoped, &Server.ask("outside", "p", &1), &match?({:error, {:unknown_agent, _}}, &1)},
      {:run, 2} =>
        {:scoped, &Server.run("p", [persona: "worker"] ++ &1), &match?({:error, _}, &1)},
      {:await, 3} =>
        {:scoped, &Server.await(job, 1_000, &1), &match?({:error, {:unknown_job, _}}, &1)},
      {:await_many, 4} =>
        {:scoped, &Server.await_many([job], :all, 0, &1),
         &match?({:error, {:unknown_job, _}}, &1)},
      {:await_many_with_lineage, 4} =>
        {:scoped, &Server.await_many_with_lineage([job], :all, 0, &1),
         &match?({:error, {:unknown_job, _}}, &1)},
      {:get_job, 2} =>
        {:scoped, &Server.get_job(job, &1), &match?({:error, {:unknown_job, _}}, &1)},
      {:job_events, 2} =>
        {:scoped, &Server.job_events(job, &1), &match?({:error, {:unknown_job, _}}, &1)},
      {:list_jobs, 1} => {:scoped, &Server.list_jobs(&1), &(&1 == [])},
      {:list_job_summaries, 2} => {:scoped, &Server.list_job_summaries(&1, :runner), &(&1 == [])},
      {:job_labels_visible?, 2} =>
        {:scoped, &Server.job_labels_visible?(job, &1), &(&1 == false)},
      {:cancel, 2} =>
        {:scoped, &Server.cancel(job, &1), &match?({:error, {:unknown_job, _}}, &1)},
      {:task_update, 2} =>
        {:scoped, &Server.task_update(task, [report: "r"] ++ &1),
         &match?({:error, {:unknown_task, _}}, &1)},

      # Not scope-aware yet: refused.
      {:backends, 1} => {unsupported.("backends"), &Server.backends(&1)},
      {:history_list, 1} => {unsupported.("history_list"), &Server.history_list(&1)},
      {:backend_spec, 2} => {unsupported.("backend_spec"), &Server.backend_spec("fake", &1)},
      {:put_persona, 3} => {unsupported.("put_persona"), &Server.put_persona("w2", %{}, &1)},
      {:delete_persona, 2} =>
        {unsupported.("delete_persona"), &Server.delete_persona("worker", &1)},
      {:start_agent, 2} => {unsupported.("start_agent"), &Server.start_agent("new", &1)},
      {:update_agent, 3} =>
        {unsupported.("update_agent"), &Server.update_agent("outside", %{}, &1)},
      {:stop_agent, 2} => {unsupported.("stop_agent"), &Server.stop_agent("outside", &1)},
      {:delete_agent, 2} => {unsupported.("delete_agent"), &Server.delete_agent("outside", &1)},
      {:message, 3} => {unsupported.("agent_message"), &Server.message("outside", "m", &1)},
      {:hook_event, 3} => {unsupported.("hook_event"), &Server.hook_event("outside", %{}, &1)},
      {:capacity, 1} => {unsupported.("capacity"), &Server.capacity(&1)},
      {:monitor, 1} => {unsupported.("monitor"), &Server.monitor(&1)},
      {:usage, 1} => {unsupported.("usage"), &Server.usage(&1)},
      {:job_changes, 1} => {unsupported.("job_changes"), &Server.job_changes(&1)},
      {:subscribe_job_changes, 1} =>
        {unsupported.("subscribe_job_changes"), &Server.subscribe_job_changes(&1)},
      {:unsubscribe_job_changes, 2} =>
        {unsupported.("unsubscribe_job_changes"), &Server.unsubscribe_job_changes(make_ref(), &1)},
      {:task_start, 3} => {unsupported.("task_start"), &Server.task_start("t", "p", &1)},
      {:task_get, 2} => {unsupported.("task_get"), &Server.task_get(task, &1)},
      {:task_list, 1} => {unsupported.("task_list"), &Server.task_list(&1)},
      {:task_message, 3} => {unsupported.("task_message"), &Server.task_message(task, "m", &1)},
      {:task_stop, 2} => {unsupported.("task_stop"), &Server.task_stop(task, &1)},
      {:task_close, 3} => {unsupported.("task_close"), &Server.task_close(task, "done", &1)},
      {:task_changes, 1} => {unsupported.("task_changes"), &Server.task_changes(&1)},

      # Read no role: the same answer with or without a scope.
      # (job_record, job_private and their wrappers return raw job data and
      # refuse any scope instead.)
      {:agent_incarnation, 2} => {:same, &Server.agent_incarnation("outside", &1)},
      {:runner_incarnations, 1} => {:same, &Server.runner_incarnations(&1)},
      {:scope_incarnations, 2} =>
        {:same, &Server.scope_incarnations(elem(Scope.new("q", %{}), 1), &1)},
      {:job_record, 2} => {:raises, &Server.job_record(job, &1)},
      {:job_hidden_from_runners?, 2} => {:same, &Server.job_hidden_from_runners?(job, &1)},
      {:runner_reach, 1} => {:same, &Server.runner_reach(&1)},
      {:job_created_by, 2} => {:raises, &Server.job_created_by(job, &1)},
      {:job_error_code, 2} => {:raises, &Server.job_error_code(job, &1)},
      {:job_private, 3} => {:raises, &Server.job_private(job, :created_by, &1)},
      {:job_visible_to_scope?, 3} =>
        {:same, &Server.job_visible_to_scope?(job, elem(Scope.new("q", %{}), 1), &1)}
    }
  end

  test "every explicit public arity taking options has a case", ctx do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Server)

    # Default-argument wrappers forward to the same implementation.
    default_wrappers =
      for {{:function, name, arity}, _, _, _, %{defaults: count}} <- docs,
          count > 0,
          wrapper_arity <- (arity - count)..(arity - 1),
          do: {name, wrapper_arity}

    public_arities = Server.__info__(:functions) -- (@plumbing ++ default_wrappers)
    case_arities = Map.keys(cases(ctx))
    missing = public_arities -- case_arities
    extra = case_arities -- public_arities

    assert missing == [], "no scope case for #{inspect(missing)}"
    assert extra == [], "scope cases without an explicit public arity: #{inspect(extra)}"
  end

  test "with scope: alone, no function runs as admin", %{scope: scope} = ctx do
    for {{name, arity}, c} <- cases(ctx) do
      api = "#{name}/#{arity}"

      case c do
        {:scoped, call, applied?} ->
          result = call.(scope: scope)
          assert applied?.(result), "#{api} did not apply the scope: #{inspect(result)}"

        {{:unsupported, tool}, call} ->
          assert call.(scope: scope) == {:error, {:scope_unsupported, tool}}, api

        {:same, call} ->
          assert call.(scope: scope) == call.([]), api

        {:raises, call} ->
          assert_raise ArgumentError, ~r/scope/, fn -> call.(scope: scope) end
      end
    end
  end

  test "a scope that is not a Scope struct is refused everywhere", ctx do
    for {{name, arity}, c} <- cases(ctx) do
      call = elem(c, 1)

      raised =
        try do
          call.(scope: %{"agents" => ["outside"]})
          false
        rescue
          e in ArgumentError -> e.message =~ "scope"
        end

      assert raised, "#{name}/#{arity} accepted a malformed scope"
    end
  end
end
