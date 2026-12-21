defmodule GenAgentServer do
  @moduledoc """
  A general agent runner on top of `GenAgent`.

    * **Personas** — named agent definitions: a backend (`"claude"`, `"codex"`,
      or one you register) plus that backend's options (model, tools,
      permissions, working directory, MCP servers, budget, ...).
    * **Agents** — long-lived, named, built from a persona plus overrides.
      Persisted with their backend session id; resumed after a crash or restart.
    * **Jobs** — every prompt is a job with a string id and an explicit
      lifecycle (`queued → running → completed | failed | cancelled | interrupted | lost`).
      Reads never consume results; jobs expire after a TTL; jobs can be awaited
      with a timeout or cancelled.
    * **`run/2`** — the subagent primitive: start a throwaway agent from a
      persona, give it one task, dispose of it when the job finishes.

  ## As a dependency

      children = [
        {GenAgentServer,
         store: {GenAgentServer.Store.File, path: "priv/agents.json"},
         base: %{"backend" => "claude",
                 "options" => %{"working_dir" => "/srv/repo"},
                 "backends" => %{"claude" => %{"model" => "haiku"}, "codex" => %{"sandbox" => "read-only"}}},
         personas: %{"reader" => %{"options" => %{"tools" => ["Read", "Grep"]}}}}
      ]

      {:ok, "reviewer"} = GenAgentServer.start_agent("reviewer", persona: "reader")
      {:ok, job} = GenAgentServer.ask("reviewer", "Summarize lib/foo.ex")
      job["result"]["text"]

      {:ok, job_id} = GenAgentServer.run("Find dead code in lib/", persona: "reader")
      {:ok, job} = GenAgentServer.await(job_id, 120_000)

  ## Standalone

  `mix gen_agent_server.serve --http` or `--stdio` exposes everything as MCP
  tools (requires the optional `:snodo` dependency). See `GenAgentServer.MCP`.

  ## Options

    * `:name` — instance name (default `GenAgentServer`). Every function takes
      `server:` to address a non-default instance.
    * `:store` — `{module, opts}` implementing `GenAgentServer.Store`
      (default `GenAgentServer.Store.Memory`).
    * `:job_store` — `{module, opts}` for outcomes, see `GenAgentServer.JobStore`.
    * `:task_store` — experimental: `{module, opts}` enabling tasks, see
      `GenAgentServer.TaskStore`. Without it the task functions return
      `{:error, :tasks_disabled}`.
    * `:task_report_tool` (`"task_update"`) — experimental: the tool a task's
      first prompt tells the worker to report with. For an application that
      serves the report under its own name and calls `task_update/2` itself
      (with `actor: :runner`, or its own check that the caller is the task's
      worker: without either it reports as admin, on any task); it renames
      nothing on this server's MCP tools. 1-64 characters of
      `A-Z a-z 0-9 _ - .`. A library option, not a `serve` setting.
    * `:base` — base layer under every persona: `"backend"` (default backend),
      `"options"` (backend-neutral, e.g. `working_dir`) and `"backends"`
      (per-backend defaults, e.g. `%{"claude" => %{"model" => "haiku"}}`).
    * `:personas`, `:agents` — seeds; saved state wins on conflict.
    * `:backends` — extra or replacement backends, see `GenAgentServer.Backends`.
    * `:max_concurrent` (8) — turns in flight across all agents; further jobs
      wait as `"queued"`. `:infinity` disables the limit.
    * `:max_concurrent_per_backend` — e.g. `%{"codex" => 2}`.
    * `:max_agents` (32 persistent), `:max_ephemeral` (256 `run` agents),
      `:job_ttl_ms` (1h), `:max_jobs` (1000 retained), `:max_pending` (1000 queued).
    * `:job_store_timeout_ms` (10000, at most 12000) — how long a submit
      waits for its acceptance write before it is refused with
      `job_store_unavailable`, measured from the caller's request, and how
      long a settled job waits for its outcome write before it is announced
      anyway.
    * `:max_delegation_depth`, `:max_delegation_children` (unlimited) — limits
      for jobs created with `:parent_job`: how many links deep a delegation
      chain may go, and how many jobs one job may delegate.
    * `:runner_job_visibility` (`:reachable`) — which jobs the plain runner
      role sees. `:reachable`: jobs that ran on the current launch of an agent
      with `runner_access`, plus the runner's own `run` jobs (after their
      agent is gone). `:all`: every job except those of task agents it cannot
      reach (the behaviour before this option). Scoped principals follow
      their scope either way.
    * `:hooks` — experimental provider hooks for agents with the server
      option `"hooks" => true` (Claude only): `url:` this server's MCP URL and
      `token_file:` the runner token file the hook authenticates with (both
      required for such agents), `command:` the hook command (default the
      absolute path of `bin/gas` plus `hook`). `mix gen_agent_server.serve
      --http --runner-token-file PATH` sets the first two.
  """

  use Supervisor

  alias GenAgentServer.Scope

  @default __MODULE__
  @call 15_000
  @task_call 60_000

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, @default),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default)
    Supervisor.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    case Keyword.get(opts, :runner_job_visibility, :reachable) do
      v when v in [:reachable, :all] ->
        :persistent_term.put({__MODULE__, name, :runner_job_visibility}, v)

      other ->
        raise ArgumentError,
              "invalid :runner_job_visibility #{inspect(other)} (expected :reachable or :all)"
    end

    report_tool = Keyword.get(opts, :task_report_tool, "task_update")

    unless is_binary(report_tool) and report_tool =~ ~r/\A[A-Za-z0-9_.-]{1,64}\z/ do
      raise ArgumentError,
            "invalid :task_report_tool #{inspect(report_tool)} (expected 1-64 characters of A-Z a-z 0-9 _ - .)"
    end

    manager = manager(name)

    {agent_store_module, _} =
      agent_store = Keyword.get(opts, :store, {GenAgentServer.Store.Memory, []})

    agent_writer =
      if agent_store_module != GenAgentServer.Store.Memory, do: agent_store_writer(name)

    {module, _} = store = Keyword.get(opts, :job_store, {GenAgentServer.JobStore.Memory, []})
    writer = if module != GenAgentServer.JobStore.Memory, do: Module.concat(name, JobStore.Writer)
    task_store = opts[:task_store]
    tasks = if task_store, do: Module.concat(name, Tasks)

    # The built-in memory store belongs to the supervisor rather than a child.
    memory_tasks =
      case task_store do
        {GenAgentServer.TaskStore.Memory, args} ->
          supervisor_table(name, :task_records, fn ->
            {:ok, ref} = GenAgentServer.TaskStore.Memory.init(args)
            ref
          end)

        _ ->
          nil
      end

    # The supervisor owns this table so close holds survive a Jobs restart.
    task_close_table =
      if tasks do
        supervisor_table(name, :task_close_holds, fn ->
          :ets.new(:task_close_holds, [:set, :public])
        end)
      end

    children = [
      {GenAgentServer.Usage, name: usage_server(name)},
      # Before the manager, which enables hooks agents in it as they launch.
      {GenAgentServer.Hooks, name: hooks_server(name)},
      # The server's agents and their prompt tasks, before the manager that
      # starts them: they stop with the server, so an in-VM restart finds the
      # names free. The task supervisor comes first so agents stop before it.
      {Task.Supervisor, name: Module.concat(name, AgentTasks)},
      {DynamicSupervisor, name: Module.concat(name, Agents), strategy: :one_for_one},
      {GenAgentServer.Store.Writer, name: agent_writer, store: agent_store},
      {GenAgentServer.Manager,
       opts
       |> Keyword.put(:name, manager)
       |> Keyword.put(:store_writer, agent_writer)
       |> Keyword.put(:tasks, tasks)
       |> Keyword.put(:hooks_server, hooks_server(name))
       |> Keyword.put(:agent_supervisor, Module.concat(name, Agents))
       |> Keyword.put(:agent_task_supervisor, Module.concat(name, AgentTasks))},
      {GenAgentServer.JobStore.Writer, name: writer, store: store},
      {GenAgentServer.Jobs,
       Keyword.merge(
         Keyword.take(opts, [
           :job_ttl_ms,
           :vm_stopping?,
           :max_jobs,
           :max_pending,
           :max_delegation_depth,
           :max_delegation_children,
           :job_store_timeout_ms,
           :runner_job_visibility,
           :max_concurrent,
           :max_concurrent_per_backend
         ]),
         name: jobs(name),
         writer: writer,
         tasks: tasks,
         task_close_table: task_close_table,
         manager: manager,
         usage: usage_server(name)
       )}
    ]

    # Last: it reads jobs to recover, and nothing else depends on it.
    children =
      if task_store,
        do:
          children ++
            [
              {GenAgentServer.Tasks,
               name: tasks,
               store: task_store,
               store_ref: memory_tasks,
               server: name,
               report_tool: report_tool}
            ],
        else: children

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp agent_store_writer(server) do
    key = {__MODULE__, :agent_store_layout}
    name = Module.concat(server, Store.Writer)

    layout =
      case Process.get(key) do
        nil ->
          # A live supervisor upgrade cannot start a newly added child.
          existing? = Process.whereis(Module.concat(server, AgentTasks)) != nil
          layout = if existing? and is_nil(Process.whereis(name)), do: :legacy, else: :ordered
          Process.put(key, layout)
          layout

        layout ->
          layout
      end

    if layout == :ordered, do: name
  end

  # OTP calls init/1 again during a live supervisor code change. Keep the
  # original table in the child specs so an eventual child restart reuses it.
  defp supervisor_table(server, kind, create) do
    owner = self()

    tables =
      Enum.filter(:ets.all(), fn table ->
        :ets.info(table, :owner) == owner and :ets.info(table, :name) == kind
      end)

    case tables do
      [] -> create.()
      [table] -> table
      tables -> active_task_table(server, kind, tables)
    end
  end

  defp active_task_table(server, kind, tables) do
    {child, field} =
      case kind do
        :task_records -> {Module.concat(server, Tasks), :ref}
        :task_close_holds -> {jobs(server), :task_close_table}
      end

    table = child |> :sys.get_state(1_000) |> Map.fetch!(field)

    if table in tables do
      table
    else
      raise ArgumentError, "cannot identify the active #{kind} table for #{inspect(server)}"
    end
  end

  # ------------------------------------------------------------- personas

  @doc "Names of available backends."
  def backends(opts \\ []) do
    with :ok <- unsupported(opts, "backends"), do: GenServer.call(manager(opts), :backends)
  end

  @doc "The registered spec (`%{module: ..}`) for a backend name."
  def backend_spec(name, opts \\ []) do
    with :ok <- unsupported(opts, "backend_spec"),
         do: GenServer.call(manager(opts), {:backend_spec, name})
  end

  @doc """
  All personas as `%{name => persona}`. With `:scope` (a
  `GenAgentServer.Scope`), runner reads of only the personas the scope lists.
  """
  def list_personas(opts \\ []) do
    scope!(opts)

    case opts[:scope] do
      %Scope{} = scope ->
        GenServer.call(manager(opts), {:persona_list, :runner})
        |> Map.filter(fn {name, _} -> Scope.persona?(scope, name) end)

      nil ->
        GenServer.call(manager(opts), {:persona_list, Keyword.get(opts, :role, :admin)})
    end
  end

  def get_persona(name, opts \\ []) do
    scope!(opts)

    case opts[:scope] do
      %Scope{} = scope ->
        if Scope.persona?(scope, name),
          do: GenServer.call(manager(opts), {:persona_get, name, :runner}),
          else: {:error, {:unknown_persona, name}}

      nil ->
        GenServer.call(manager(opts), {:persona_get, name, Keyword.get(opts, :role, :admin)})
    end
  end

  @doc """
  Create or replace a persona. `attrs` is
  `%{"description", "backend", "options", "extends"}`; see `GenAgentServer.Persona`.
  The resolved options are validated by the backend before anything is saved,
  as are those of every persona extending this one
  (`{:error, {:invalid_descendant, name, reason}}`).
  Running agents pick up changes on `update_agent/3`.
  """
  def put_persona(name, attrs, opts \\ []) do
    with :ok <- unsupported(opts, "put_persona"),
         do: GenServer.call(manager(opts), {:persona_put, name, stringify(attrs)})
  end

  def delete_persona(name, opts \\ []) do
    with :ok <- unsupported(opts, "delete_persona"),
         do: GenServer.call(manager(opts), {:persona_delete, name})
  end

  # --------------------------------------------------------------- agents

  @doc """
  Start a persistent agent. Options: `:persona`, `:backend`, `:options`
  (string-keyed overrides on top of the persona), `:runner_access` and
  `:labels` (a map of string keys and values, see `GenAgentServer.Labels`).
  """
  def start_agent(name, opts \\ []) do
    with :ok <- unsupported(opts, "start_agent") do
      attrs = %{
        "persona" => opts[:persona],
        "backend" => opts[:backend],
        "options" => stringify(opts[:options] || %{})
      }

      # Defaults to false in the manager when absent; a supplied value must be a boolean.
      attrs =
        if Keyword.has_key?(opts, :runner_access),
          do: Map.put(attrs, "runner_access", opts[:runner_access]),
          else: attrs

      attrs =
        if is_nil(opts[:labels]),
          do: attrs,
          else: Map.put(attrs, "labels", string_keys(opts[:labels]))

      # Internal: set by tasks, see `GenAgentServer.Tasks`.
      attrs =
        if opts[:incarnation],
          do: Map.put(attrs, "incarnation", opts[:incarnation]),
          else: attrs

      GenServer.call(manager(opts), {:agent_start, name, attrs}, @call)
    end
  end

  @doc """
  Change an agent's definition and restart it, keeping its conversation.
  `changes`: `"persona"`, `"backend"`, `"options"` (merged; null unsets),
  `"replace_options"`, `"reset_session"`, `"force"` (interrupt if busy),
  `"runner_access"`, `"labels"` (merged; a key set to null is removed).
  Switching backend always starts a new session. An update that changes only
  `"labels"` does not restart the agent and works while it is busy.
  """
  def update_agent(name, changes, opts \\ []) do
    with :ok <- unsupported(opts, "update_agent"),
         do: GenServer.call(manager(opts), {:agent_update, name, stringify(changes)}, @call)
  end

  @doc "Stop and forget an agent."
  def stop_agent(name, opts \\ []) do
    with :ok <- unsupported(opts, "stop_agent") do
      # Internal `:incarnation`: leave a later agent of the same name alone.
      message =
        if inc = opts[:incarnation],
          do: {:agent_stop, name, inc},
          else: {:agent_stop, name}

      GenServer.call(manager(opts), message, @call)
    end
  end

  @doc "Delete an agent, including a quarantined definition."
  def delete_agent(name, opts \\ []) do
    with :ok <- unsupported(opts, "delete_agent"), do: stop_agent(name, opts)
  end

  def get_agent(name, opts \\ []) do
    scope!(opts)
    GenServer.call(manager(opts), {:agent_get, name, role(opts)})
  end

  @doc """
  List agents. `:labels` filters by labels: only agents carrying every given
  pair with exactly that value are returned. An invalid filter returns
  `{:error, {:invalid_labels, reason}}`.
  """
  def list_agents(opts \\ []) do
    scope!(opts)
    filter = string_keys(opts[:labels] || %{})

    with :ok <- GenAgentServer.Labels.validate(filter) do
      GenServer.call(manager(opts), {:agent_list, role(opts), filter})
    end
  end

  @doc false
  def agent_incarnation(name, opts \\ []) do
    with :ok <- internal!(opts), do: GenServer.call(manager(opts), {:incarnation, name})
  end

  @doc false
  def runner_incarnations(opts \\ []) do
    with :ok <- internal!(opts), do: GenServer.call(manager(opts), :runner_incarnations)
  end

  @doc false
  # Agents (with their current launch) that `scope` reaches.
  def scope_incarnations(%Scope{} = scope, opts \\ []) do
    with :ok <- internal!(opts),
         do: GenServer.call(manager(opts), {:scoped_incarnations, scope}, @call)
  end

  @doc false
  # The job with its server-defined error code, read together.
  def job_record(job_id, opts \\ []) do
    with :ok <- raw_read!(opts) do
      case :ets.lookup(GenAgentServer.Jobs.table(jobs(opts)), job_id) do
        [{_, job, priv}] -> {job, priv[:error_code]}
        [] -> nil
      end
    end
  end

  @doc """
  Whether the plain runner role may not see job `job_id`, under the server's
  `:runner_job_visibility` (see Options). True for an unknown job.
  `get_job/2`, `await/3` and `list_jobs/1` apply it with `actor: :runner`,
  and `GenAgentServer.RunnerView` reads jobs with it and the runner
  projection together. Scoped principals follow the scope rules instead.
  """
  def job_hidden_from_runners?(job_id, opts \\ []) do
    with :ok <- internal!(opts), do: reject_hidden([%{"id" => job_id}], opts) == []
  end

  # Jobs the plain runner role sees. Always: a task agent's job only while
  # the runner reaches that launch of the agent, like the task itself. With
  # :reachable (default), likewise every job, except the runner's own `run`
  # jobs, which stay visible after their agent is disposed. A job that
  # cannot be read (evicted since it was listed) is hidden.
  defp reject_hidden(list, opts) do
    table = jobs(opts) |> GenAgentServer.Jobs.table() |> :ets.whereis()
    all? = runner_job_visibility(opts) == :all

    launches = job_launches(list, table)

    needs_reach? = fn
      {:own, _, _} -> false
      {:task, _, _} -> true
      {:other, _, _} -> not all?
    end

    # A caller listing many jobs can pass the reach it fetched once.
    {reachable, launches} =
      cond do
        is_map(opts[:runner_reach]) ->
          {opts[:runner_reach], launches}

        Enum.any?(launches, fn {_, launch} -> needs_reach?.(launch) end) ->
          reachable = reachable_incarnations(opts)
          # Jobs may expire while this call waits on the Manager.
          {reachable, job_launches(list, table)}

        true ->
          {%{}, launches}
      end

    Enum.filter(list, fn %{"id" => id} ->
      case launches[id] do
        nil -> false
        {:own, _, _} -> true
        {:other, _, _} when all? -> true
        {_, agent, inc} -> is_binary(inc) and reachable[agent] == inc
      end
    end)
  end

  # Selected, not looked up: a row can be large and these reads are polled.
  defp job_launches(list, table) do
    read_job_table(table, %{}, fn ->
      for %{"id" => id} <- list,
          is_binary(id),
          launch <- :ets.select(table, launch(id)),
          into: %{},
          do: {id, launch}
    end)
  end

  defp read_job_table(:undefined, empty, _read), do: empty

  defp read_job_table(table, empty, read) do
    read.()
  rescue
    error in ArgumentError ->
      if :ets.info(table) == :undefined, do: empty, else: reraise(error, __STACKTRACE__)
  end

  defp runner_job_visibility(opts),
    do: :persistent_term.get({__MODULE__, instance(opts), :runner_job_visibility}, :reachable)

  @doc false
  # The plain runner's reach (agent name to launch), fetched once for a
  # request that checks many jobs: pass it back as `runner_reach:`.
  def runner_reach(opts \\ []) do
    with :ok <- internal!(opts), do: reachable_incarnations(opts)
  end

  # The kind of job and the agent launch it ran on. The first matching clause
  # wins: a task job without an incarnation still reads as a task job. Own:
  # created by the plain runner token (no principal), like a scoped
  # principal's own jobs, visible whatever became of the agent.
  defp launch(id) do
    task = {id, %{"agent" => :"$1"}, %{task: true, incarnation: :"$2"}}
    own = {id, :_, %{created_by: :runner, principal: nil}}
    other = {id, %{"agent" => :"$1"}, %{incarnation: :"$2"}}

    [
      {task, [], [{{:task, :"$1", :"$2"}}]},
      {{id, :_, %{task: true}}, [], [{{:task, nil, nil}}]},
      {own, [], [{{:own, nil, nil}}]},
      {other, [], [{{:other, :"$1", :"$2"}}]},
      {{id, :_, :_}, [], [{{:other, nil, nil}}]}
    ]
  end

  # For runner reads: no answer means nothing of a task agent is shown.
  defp reachable_incarnations(opts) do
    runner_incarnations(opts)
  catch
    :exit, _ -> %{}
  end

  @doc false
  # Who created the job (`:admin` or `:runner`); kept out of the job map.
  def job_created_by(job_id, opts \\ []) do
    with :ok <- raw_read!(opts), do: job_private(job_id, :created_by, opts)
  end

  @doc false
  # A server-defined code for a failed job (never backend text).
  def job_error_code(job_id, opts \\ []) do
    with :ok <- raw_read!(opts), do: job_private(job_id, :error_code, opts)
  end

  @doc false
  def job_private(job_id, key, opts) do
    with :ok <- raw_read!(opts) do
      case :ets.lookup(GenAgentServer.Jobs.table(jobs(opts)), job_id) do
        [{_, _, priv}] -> Map.get(priv, key)
        [] -> nil
      end
    end
  end

  @doc "Push an external event into an agent (`handle_event/2` turns it into a turn)."
  def notify(name, event, opts \\ []) do
    scope!(opts)
    # With `actor: :runner` the access check and the pid lookup are one
    # manager operation: the notify goes to the instance that was checked.
    msg =
      case role(opts, :actor) do
        :admin -> {:whereis, name}
        role -> {:whereis, name, role, :steer}
      end

    case GenServer.call(manager(opts), msg) do
      nil -> {:error, {:unknown_agent, name}}
      pid -> GenAgent.Client.notify(pid, event)
    end
  end

  @doc """
  Experimental. Send `text` to a running agent without starting a turn, by one
  route, chosen per call:

    * `"live"` -- joined to the running turn (`GenAgent.deliver/3`, for
      backends that support it, such as Claude with `mode: "duplex"`);
    * `"context"` -- no turn is running, so it is context for the next one;
    * `"hook"` -- live delivery is unsupported or has no session yet, and the
      agent has hooks enabled: it is queued for the next tool call or prompt.

  Options: `:from` (a self-asserted sender label, default `"unknown"`),
  `:actor` (`:runner` limits this to agents runners may reach, other than
  task agents). `:scope` is refused with `{:error, {:scope_unsupported,
  "agent_message"}}`. Returns
  `{:ok, %{"route" => route}}`, plus `"pending"` for the hook route.
  `{:error, {:delivery_failed, name, kind}}` means live delivery failed and
  no other route was tried.
  """
  # Internal `:incarnation`: deliver only to that agent launch. It is checked
  # just before each route, but delivery is by name, so an agent replaced
  # between the two still receives the text.
  def message(name, text, opts \\ []) do
    role = role(opts, :actor)

    with :ok <- scope_unsupported(role, "agent_message"),
         {:ok, from} <- GenAgentServer.Hooks.validate(text, opts[:from]),
         :ok <- runner_may_steer(name, role, opts) do
      join_only = opts[:join_only] == true

      case deliver_live(name, text, from, role, opts) do
        # `join_only` (internal, for task answers): never queued for later.
        fallback when fallback in [:fallback, :no_session] and join_only ->
          {:error, :not_live}

        :fallback ->
          queue_for_hooks(name, text, from, role, opts, false)

        :no_session ->
          queue_for_hooks(name, text, from, role, opts, true)

        result ->
          result
      end
    end
  end

  # `:fallback` only when nothing can have been delivered. Core answers `:idle`
  # itself, so the status is never read ahead of the delivery.
  defp deliver_live(name, text, from, role, opts) do
    if GenAgentServer.Hooks.live?(hooks_server(opts), name, role) do
      with :ok <- same_launch(name, opts) do
        case {deliver(name, text, from, :join), opts[:join_only] == true} do
          {{:ok, _}, _} -> {:ok, %{"route" => "live"}}
          {{:error, :idle}, true} -> {:error, :idle}
          {{:error, :idle}, false} -> deliver_context(name, text, from, opts)
          {error, _} -> delivery_error(name, error)
        end
      end
    else
      :fallback
    end
  end

  defp deliver_context(name, text, from, opts) do
    with :ok <- same_launch(name, opts) do
      case deliver(name, text, from, :context) do
        {:ok, _} -> {:ok, %{"route" => "context"}}
        error -> delivery_error(name, error)
      end
    end
  end

  # A task agent is steered by admins only: its session holds the task's
  # report key.
  defp runner_may_steer(_name, :admin, _opts), do: :ok

  defp runner_may_steer(name, :runner, opts) do
    if GenServer.call(manager(opts), {:task_agent?, name}),
      do: {:error, {:unknown_agent, name}},
      else: :ok
  end

  defp same_launch(name, opts) do
    case opts[:incarnation] do
      nil ->
        :ok

      inc ->
        if agent_incarnation(name, opts) == inc,
          do: :ok,
          else: {:error, {:unknown_agent, name}}
    end
  end

  # An exit (the agent stopped mid-call) leaves the outcome unknown.
  defp deliver(name, text, from, mode) do
    GenAgent.deliver(name, text, mode: mode, from: from)
  catch
    :exit, _ -> {:error, :deliver_failed}
  end

  defp delivery_error(_name, {:error, :unsupported}), do: :fallback
  defp delivery_error(_name, {:error, :no_active_session}), do: :no_session

  defp delivery_error(_name, {:error, {:unsupported, _}}), do: :fallback

  # Only the kind is kept: a reason can carry backend text.
  defp delivery_error(name, {:error, reason}),
    do: {:error, {:delivery_failed, name, delivery_kind(reason)}}

  defp delivery_kind(kind) when kind in [:deliver_busy, :invalid_text, :halted, :not_found],
    do: kind

  defp delivery_kind({:invalid_from, _}), do: :invalid_from
  defp delivery_kind(_reason), do: :deliver_failed

  # `live?`: the agent takes live delivery but has no session yet, so without
  # hooks the error says that instead of naming hooks.
  defp queue_for_hooks(name, text, from, role, opts, live?) do
    with :ok <- same_launch(name, opts) do
      case GenAgentServer.Hooks.message(hooks_server(opts), name, text, from, role) do
        {:ok, pending} -> {:ok, %{"route" => "hook", "pending" => pending}}
        {:error, :not_enabled} when live? -> {:error, {:delivery_failed, name, :no_session}}
        {:error, :not_enabled} -> not_enabled(name, role, opts)
        other -> other
      end
    end
  end

  @doc false
  # Called by `bin/gas hook` through the hook_event tool. Returns
  # `{:ok, output | nil}`: output is the hook's JSON reply, if any. Option
  # `:generation` is the launch generation from the hook command; a missing
  # or stale one gets no output and drains nothing.
  def hook_event(name, event, opts \\ []) do
    role = role(opts, :actor)

    with :ok <- scope_unsupported(role, "hook_event") do
      server = hooks_server(opts)

      case GenAgentServer.Hooks.event(server, name, event, opts[:generation], role) do
        {:error, :not_enabled} -> not_enabled(name, role, opts)
        other -> other
      end
    end
  end

  # An agent the caller may see but without hooks gets a pointer to submit and
  # notify; anything else is unknown (a runner learns nothing more).
  defp not_enabled(name, role, opts) do
    case get_agent(name, server: instance(opts), role: role) do
      {:ok, _} -> {:error, {:hooks_not_enabled, name}}
      _ -> {:error, {:unknown_agent, name}}
    end
  end

  # ----------------------------------------------------------------- jobs

  @doc """
  Queue a prompt on an agent. Returns a job id immediately.
  A non-nil `:label` must be a UTF-8 binary, atom or number. Atoms and
  numbers become strings. Other values return `{:error, :invalid_label}`
  before admission.

  `:parent_job` marks the job as delegated from that running job: the new job
  records `"parent_job"`, `"root_job"` and `"depth"`, and the delegation
  limits apply (`{:error, {:delegation_limit, :depth | :children, max}}`). A
  parent that is unknown, not visible to the caller or not running returns
  `{:error, {:invalid_parent_job, :unknown | :not_running}}`.
  """
  def submit(agent, prompt, opts \\ []) when is_binary(prompt) do
    scope!(opts)

    with {:ok, label} <- normalize_label(opts[:label]) do
      opts = if opts[:scope], do: Keyword.put(opts, :actor, :runner), else: opts
      meta = Map.new(Keyword.take(opts, submit_meta_keys(opts[:actor])))

      # Only the task process can use an ID recorded before submission.
      meta =
        if opts[:task_retry_id] && meta[:task_id] &&
             self() == Process.whereis(Module.concat(instance(opts), Tasks)),
           do: Map.put(meta, :task_retry_id, opts[:task_retry_id]),
           else: meta

      submit_job(agent, prompt, Map.put(meta, :label, label), opts)
    end
  end

  # `:task_id` and `:incarnation` mark a job as a task's own, and `:preview`
  # replaces its prompt preview. Only the Tasks process sets them, and it never
  # submits as a runner.
  defp submit_meta_keys(:runner), do: [:ephemeral, :actor, :parent_job, :scope]

  defp submit_meta_keys(_actor),
    do: [:ephemeral, :actor, :incarnation, :task_id, :parent_job, :preview]

  defp normalize_label(nil), do: {:ok, nil}

  defp normalize_label(value) when is_atom(value) or is_number(value), do: {:ok, to_string(value)}

  defp normalize_label(value) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: {:error, :invalid_label}
  end

  defp normalize_label(_), do: {:error, :invalid_label}

  defp submit_job(agent, prompt, meta, opts) do
    # Each call into Jobs carries when it was sent: the wait for the
    # acceptance write is measured from there, inside the call's timeout.
    meta = Map.put(meta, :sent_at, System.monotonic_time(:millisecond))

    # Jobs never waits on the manager: for an agent it has not heard of yet, we
    # look it up and resubmit with what we found.
    case GenServer.call(jobs(opts), {:submit, agent, prompt, meta}, @call) do
      {:error, :lookup_needed} ->
        case lookup_target(agent, opts) do
          nil ->
            {:error, {:unknown_agent, agent}}

          {:error, _} = e ->
            e

          t ->
            meta = %{meta | sent_at: System.monotonic_time(:millisecond)} |> Map.put(:target, t)
            GenServer.call(jobs(opts), {:submit, agent, prompt, meta}, @call)
        end

      other ->
        other
    end
  end

  defp lookup_target(agent, opts) do
    GenServer.call(manager(opts), {:job_target, agent}, 5_000)
  catch
    :exit, _ -> {:error, :manager_unavailable}
  end

  @doc """
  Submit and wait. Returns the job (possibly still running if `timeout` passed).
  `opts` go to `submit/3` and `await/3`, so `actor: :runner` or a `:scope`
  also applies the caller's job visibility to the wait.
  """
  def ask(agent, prompt, opts \\ []) do
    with {:ok, _view} <- job_view(opts),
         {:ok, id} <- submit(agent, prompt, opts),
         do: await(id, Keyword.get(opts, :timeout, 300_000), opts)
  end

  @doc """
  The subagent primitive: start a throwaway agent (from `:persona`,
  `:backend`, `:options`), submit `prompt`, and dispose of the agent when the
  job finishes. Returns `{:ok, job_id}`. Takes `:parent_job` like `submit/3`.

  `:labels` sets the throwaway agent's labels, validated as in
  `start_agent/2` (`{:error, {:invalid_labels, reason}}` before anything
  starts). They are returned by `get_agent/2` and `list_agents/1` and match
  the `:labels` filter while the agent exists, but a scope's `agent_labels`
  selector never matches a run agent.
  """
  def run(prompt, opts \\ []) do
    scope!(opts)

    attrs = %{
      "persona" => opts[:persona],
      "backend" => opts[:backend],
      "options" => stringify(opts[:options] || %{}),
      "ephemeral" => true,
      "runner" => opts[:actor] == :runner or not is_nil(opts[:scope]),
      "scope" => opts[:scope]
    }

    attrs =
      if is_nil(opts[:labels]),
        do: attrs,
        else: Map.put(attrs, "labels", string_keys(opts[:labels]))

    with :ok <- check_lineage(opts),
         {:ok, agent, inc} <- GenServer.call(manager(opts), {:agent_start_run, attrs}, @call) do
      dispose = fn -> GenServer.call(manager(opts), {:agent_dispose, agent, inc}, @call) end

      try do
        submit(agent, prompt, Keyword.put(opts, :ephemeral, true))
      catch
        # A submit that never answered left no job to dispose of the agent.
        :exit, reason ->
          dispose.()
          exit(reason)
      else
        {:ok, id} ->
          {:ok, id}

        error ->
          dispose.()
          error
      end
    end
  end

  # Refuse a bad parent_job before starting a throwaway agent for it.
  defp check_lineage(opts) do
    if not is_nil(opts[:parent_job]) or
         match?(%Scope{session_agent: a} when is_binary(a), opts[:scope]) do
      meta = %{parent_job: opts[:parent_job], actor: opts[:actor], scope: opts[:scope]}
      GenServer.call(jobs(opts), {:check_lineage, meta}, @call)
    else
      :ok
    end
  end

  @doc """
  Wait up to `timeout` ms for a job to finish; returns the job either way.
  Option `view: :summary` returns only id, status, timestamps and numeric progress.

  With `actor: :runner` or a `:scope`, a job the caller may not see is
  `{:error, {:unknown_job, id}}`, checked before and after the wait (access
  can be revoked meanwhile). The job is returned as stored;
  `GenAgentServer.RunnerView.await/3` returns what a runner may read of it.
  """
  def await(job_id, timeout \\ 300_000, opts \\ []) do
    scope!(opts)

    with {:ok, view} <- job_view(opts),
         :ok <- scope_visible(job_id, opts),
         {:ok, job} <- GenServer.call(jobs(opts), {:await, job_id, timeout}, timeout + @call),
         :ok <- scope_visible(job_id, opts) do
      {:ok, GenAgentServer.JobView.apply(job, view)}
    end
  end

  @doc """
  Wait for `:any` or `:all` of 1 to 32 job IDs, using one timeout in
  milliseconds (0 to 600,000). Returns snapshots in input order with
  duplicates removed. Already finished jobs count toward the condition.

  A timeout returns the latest snapshots without cancelling work. A missing,
  expired or inaccessible job returns `{:error, {:unknown_job, id}}`.
  Visibility is checked before and after waiting. Use
  `GenAgentServer.RunnerView.await_many/4` for runner-facing projection.
  """
  def await_many(job_ids, mode, timeout \\ 300_000, opts \\ []) do
    scope!(opts)

    with {:ok, view} <- job_view(opts),
         {:ok, jobs, _} <- await_job_set(job_ids, mode, timeout, opts, false) do
      {:ok, Enum.map(jobs, &GenAgentServer.JobView.apply(&1, view))}
    end
  end

  @doc false
  def await_many_with_lineage(job_ids, mode, timeout, opts) do
    scope!(opts)
    await_job_set(job_ids, mode, timeout, opts, true)
  end

  defp await_job_set(job_ids, mode, timeout, opts, include_lineage?) do
    started = System.monotonic_time(:millisecond)

    with {:ok, ids} <- wait_ids(job_ids),
         :ok <- wait_condition(mode, timeout),
         :ok <- require_visible_jobs(ids, visible_job_ids(ids, opts)),
         {:ok, jobs} <-
           GenServer.call(
             jobs(opts),
             {:await_many, ids, mode, started + timeout},
             max(0, started + timeout - System.monotonic_time(:millisecond)) + @call
           ) do
      # Use the same final visibility snapshot for requested jobs and for any
      # lineage the caller's view might expose.
      lineage = if include_lineage?, do: job_lineage_ids(jobs), else: []
      visible = visible_job_ids(Enum.uniq(ids ++ lineage), opts)

      with :ok <- require_visible_jobs(ids, visible),
           do: {:ok, jobs, MapSet.new(visible)}
    end
  end

  defp job_lineage_ids(jobs) do
    for job <- jobs, field <- ~w(parent_job root_job), id = job[field], is_binary(id), do: id
  end

  defp wait_ids(ids) when is_list(ids) and length(ids) in 1..32 do
    if Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: {:ok, Enum.uniq(ids)},
      else: {:error, :invalid_wait_ids}
  end

  defp wait_ids(_), do: {:error, :invalid_wait_ids}

  defp wait_condition(mode, _timeout) when mode not in [:any, :all],
    do: {:error, :invalid_wait_mode}

  defp wait_condition(_mode, timeout) when is_integer(timeout) and timeout in 0..600_000, do: :ok
  defp wait_condition(_mode, _timeout), do: {:error, :invalid_wait_timeout}

  defp require_visible_jobs(ids, visible) do
    case ids -- visible do
      [] -> :ok
      [hidden | _] -> {:error, {:unknown_job, hidden}}
    end
  end

  defp visible_job_ids(ids, name) when is_atom(name), do: ids

  defp visible_job_ids(ids, opts) do
    jobs = Enum.map(ids, &%{"id" => &1})

    visible =
      case {ids, opts[:scope], opts[:actor]} do
        {[], _, _} -> []
        {_, %Scope{} = scope, _} -> scoped_jobs(jobs, scope, opts)
        {_, nil, :runner} -> reject_hidden(jobs, Keyword.delete(opts, :runner_reach))
        _ -> jobs
      end

    Enum.map(visible, & &1["id"])
  end

  @doc """
  Read a job without consuming it. Option `view: :summary` returns only id,
  status, timestamps and numeric progress counters.

  With `actor: :runner` (the plain runner role, see
  `job_hidden_from_runners?/2`) or a `:scope`, a job the caller may not see
  is `{:error, {:unknown_job, id}}`. The job is returned as stored;
  `GenAgentServer.RunnerView.get_job/2` returns what a runner may read of
  it.
  """
  def get_job(job_id, opts \\ []) do
    scope!(opts)

    with {:ok, view} <- job_view(opts),
         :ok <- scope_visible(job_id, opts) do
      table = GenAgentServer.Jobs.table(jobs(opts))

      case view do
        :summary ->
          GenAgentServer.JobView.fetch(table, job_id)

        :full ->
          case :ets.lookup(table, job_id) do
            [{_, job, _}] -> {:ok, job}
            [] -> {:error, {:unknown_job, job_id}}
          end
      end
    end
  end

  @doc """
  Read a page from the in-memory event journal of a retained job.

  Without `:cursor`, start at the oldest retained event. Pass the returned
  `"cursor"` to resume exclusively after that page. Events are ordered by
  receipt. `"has_more"` indicates another page is currently available.
  `"gap"` means earlier events were evicted, the job was restored without
  its journal, or the cursor belongs to a different journal. In that case
  the page starts at the oldest available event.

  The journal keeps the latest 64 events received from the best-effort
  agent relay. Each has a normalized kind and a UTC receipt time. Text,
  backend errors, tool names, arguments and results are excluded. A job's
  status is returned even when the page is empty. Terminal jobs can be
  read until they expire. The job result has its own retention and can be
  read with `get_job/2`.

  Options include `:server`, `:limit` (1–64, default 20), `:actor` (default
  `:admin`), and `:scope`. Runners and scoped principals can read the
  journal of their own visible jobs. Missing and inaccessible jobs return
  `{:error, {:unknown_job, id}}`. Malformed or future cursors for this
  journal return `{:error, :invalid_cursor}`.
  """
  def job_events(job_id, opts \\ [])

  def job_events(job_id, server) when is_atom(server), do: job_events(job_id, server: server)

  def job_events(job_id, opts) do
    scope!(opts)
    limit = Keyword.get(opts, :limit, 20)
    actor = Keyword.get(opts, :actor, :admin)

    cond do
      actor not in [:admin, :runner] or Keyword.has_key?(opts, :role) ->
        {:error, :invalid_actor}

      not is_integer(limit) or limit not in 1..64 ->
        {:error, :invalid_limit}

      not is_binary(job_id) or job_id == "" ->
        {:error, {:unknown_job, job_id}}

      true ->
        with pid when is_pid(pid) <- Process.whereis(jobs(opts)),
             :ok <- scope_visible(job_id, opts) do
          read_job_events(pid, job_id, opts[:cursor], limit, role(opts, :actor))
        else
          nil -> {:error, {:unknown_job, job_id}}
          {:error, _} = error -> error
        end
    end
  end

  defp read_job_events(pid, id, cursor, limit, role) do
    GenServer.call(pid, {:job_events, id, cursor, limit, role}, @call)
  catch
    :exit, {reason, {GenServer, :call, _}}
    when reason in [:noproc, :normal, :shutdown, :killed] ->
      {:error, {:unknown_job, id}}
  end

  @doc """
  List jobs, newest first. Filters: `:agent`, `:status`, `:labels`,
  `:limit` (50). Option `view: :summary` returns compact entries (raises
  `ArgumentError` for an unknown view).

  `:labels` matches the job's `"labels"`: a snapshot of its agent's labels
  taken when the job was submitted. Only jobs carrying every given pair with
  exactly that value are returned; an empty filter matches all. An invalid
  filter returns `{:error, {:invalid_labels, reason}}`. With `actor: :runner`
  or a `:scope`, the filter only narrows the jobs the caller can already see:
  for `actor: :runner` it matches only jobs whose agent had `runner_access`
  when the job was submitted, for a `:scope` only the principal's own jobs.
  """
  def list_jobs(opts \\ []) do
    scope!(opts)
    filter = string_keys(opts[:labels] || %{})

    with :ok <- GenAgentServer.Labels.validate(filter) do
      do_list_jobs(Keyword.put(opts, :labels, filter))
    end
  end

  defp do_list_jobs(opts) do
    runner? = not is_nil(opts[:scope]) or opts[:actor] == :runner

    view =
      case job_view(opts) do
        {:ok, v} ->
          v

        {:error, :invalid_view} ->
          raise ArgumentError, "invalid job view (expected :full or :summary)"
      end

    case view do
      :summary ->
        list_job_summaries(opts, if(runner?, do: :runner, else: :admin))

      :full ->
        GenAgentServer.Jobs.table(jobs(opts))
        |> :ets.tab2list()
        |> Enum.filter(fn {_, job, priv} ->
          job_labels_match?(job, priv, opts)
        end)
        |> Enum.map(&elem(&1, 1))
        |> Enum.filter(
          &((is_nil(opts[:agent]) or &1["agent"] == opts[:agent]) and
              (is_nil(opts[:status]) or &1["status"] == opts[:status]))
        )
        |> visible_jobs(opts, if(opts[:scope], do: :runner, else: opts[:actor]))
        |> take_recent_jobs(opts)
    end
  end

  defp job_labels_match?(job, priv, opts) do
    filter = opts[:labels]

    map_size(filter) == 0 or
      (labels_visible?(priv, opts) and
         GenAgentServer.Labels.matches?(job["labels"] || %{}, filter))
  end

  # Who sees and may match a job's labels: an admin always; the plain runner
  # if the agent had runner_access when the job was submitted (it could read
  # the agent's labels then); a scoped principal only on its own jobs, since
  # a snapshot may predate its reach (a relabel, its session agent).
  defp labels_visible?(priv, opts) do
    case {opts[:scope], opts[:actor] == :runner} do
      {%Scope{name: name}, _} -> priv[:principal] == name
      {nil, true} -> priv[:runner_labels] == true
      {nil, false} -> true
    end
  end

  @doc """
  Whether a caller may see job `job_id`'s labels: always for an admin; with
  `actor: :runner`, only if the agent had `runner_access` when the job was
  submitted; with a `:scope`, only on the principal's own jobs. False for an
  unknown job.

  `get_job/2` and `list_jobs/1` return jobs as stored, labels included;
  `GenAgentServer.RunnerView` applies this rule to what it returns, as the
  MCP adapter does for runner responses.
  """
  def job_labels_visible?(job_id, opts \\ []) do
    scope!(opts)
    table = GenAgentServer.Jobs.table(jobs(opts))
    spec = [{{job_id, :_, %{principal: :"$1", runner_labels: :"$2"}}, [], [{{:"$1", :"$2"}}]}]

    case :ets.select(table, spec) do
      [{principal, runner_labels}] ->
        labels_visible?(%{principal: principal, runner_labels: runner_labels}, opts)

      [] ->
        false
    end
  end

  @doc false
  # `:labels` must already be validated (the MCP adapter does it).
  def list_job_summaries(opts, role) when role in [:admin, :runner] do
    scope!(opts)
    opts = Keyword.put(opts, :labels, string_keys(opts[:labels] || %{}))

    case opts[:scope] do
      %Scope{} = scope ->
        GenAgentServer.Jobs.table(jobs(opts))
        |> GenAgentServer.JobView.select(opts, :runner)
        |> visible_jobs(opts, :runner)
        |> Enum.map(fn job ->
          # Progress counters only for the principal's own jobs.
          if job_private(job["id"], :principal, server_only(opts)) == scope.name,
            do: job,
            else: Map.delete(job, "progress")
        end)
        |> take_recent_jobs(opts)

      nil ->
        GenAgentServer.Jobs.table(jobs(opts))
        |> GenAgentServer.JobView.select(opts, role)
        |> visible_jobs(opts, role)
        |> take_recent_jobs(opts)
    end
  end

  defp visible_jobs(list, opts, role) do
    case opts[:scope] do
      %Scope{} = scope -> scoped_jobs(list, scope, opts)
      nil when role == :runner -> reject_hidden(list, opts)
      nil -> list
    end
  end

  @doc false
  # A scoped principal sees its own jobs, the jobs of its session agent (the
  # parents of its delegated jobs), and jobs that ran on an agent launch its
  # scope reaches now.
  def job_visible_to_scope?(job_id, %Scope{} = scope, opts \\ []) do
    with :ok <- internal!(opts), do: scoped_jobs([%{"id" => job_id}], scope, opts) != []
  end

  # With `:scope` or `actor: :runner`, a job the caller may not read is an
  # unknown job.
  defp scope_visible(_job_id, name) when is_atom(name), do: :ok

  defp scope_visible(job_id, opts) do
    visible? =
      case {opts[:scope], opts[:actor]} do
        {%Scope{} = scope, _} ->
          job_visible_to_scope?(job_id, scope, opts)

        # A caller-supplied reach must not widen what a runner sees.
        {nil, :runner} ->
          not job_hidden_from_runners?(job_id, Keyword.delete(opts, :runner_reach))

        {nil, _} ->
          true
      end

    if visible?, do: :ok, else: {:error, {:unknown_job, job_id}}
  end

  defp scoped_jobs(list, scope, opts) do
    table = jobs(opts) |> GenAgentServer.Jobs.table() |> :ets.whereis()

    reachable =
      try do
        scope_incarnations(scope, server_only(opts))
      catch
        :exit, _ -> %{}
      end

    # Reads only the agent name and the private row, not the whole job.
    read_job_table(table, [], fn ->
      Enum.filter(list, fn %{"id" => id} ->
        case :ets.select(table, [
               {{id, :"$1", :"$2"}, [], [{{{:map_get, "agent", :"$1"}, :"$2"}}]}
             ]) do
          [{agent, priv}] ->
            priv[:principal] == scope.name or
              (is_binary(scope.session_agent) and agent == scope.session_agent) or
              (is_binary(priv[:incarnation]) and reachable[agent] == priv.incarnation)

          [] ->
            false
        end
      end)
    end)
  end

  # The access role of a call: `{:scoped, scope}` when a scope is given,
  # else `:role` as given, or for `:actor` (as before) `:runner` or `:admin`.
  defp role(opts, key \\ :role) do
    scope!(opts)

    case {opts[:scope], key} do
      {%Scope{} = scope, _} -> {:scoped, scope}
      {nil, :actor} -> if(opts[:actor] == :runner, do: :runner, else: :admin)
      {nil, :role} -> Keyword.get(opts, :role, :admin)
    end
  end

  # `scope:` is a `GenAgentServer.Scope` or absent. Anything else (a decoded
  # config map) must not be read as no scope, which is admin.
  defp scope!(opts) when is_list(opts) do
    case opts[:scope] do
      nil -> :ok
      %Scope{} -> :ok
      _ -> raise ArgumentError, "scope: must be a GenAgentServer.Scope or nil"
    end
  end

  defp scope!(_opts), do: :ok

  # A function that is not scope-aware: a scope is refused, never ignored
  # (ignoring it would run the call as admin).
  defp unsupported(opts, tool) do
    scope!(opts)
    if is_list(opts) and opts[:scope], do: {:error, {:scope_unsupported, tool}}, else: :ok
  end

  # Internal helpers and plain-runner predicates answer the same whoever
  # calls (no role is read), so a scope changes nothing; a malformed one is
  # still refused.
  defp internal!(opts), do: scope!(opts)

  # Reads that return a job's raw record or private fields: no caller
  # identity applies to them, so a scope is a programming error, not a
  # filter that could be silently ignored.
  defp raw_read!(opts) do
    if is_list(opts) and not is_nil(opts[:scope]),
      do: raise(ArgumentError, "scope: is not accepted here: this read returns raw job data"),
      else: :ok
  end

  # Only the instance, for internal helpers called on a caller's behalf.
  defp server_only(opts) when is_list(opts), do: Keyword.take(opts, [:server])
  defp server_only(opts), do: opts

  # Functions that are not scope-aware yet refuse a scope rather than
  # ignore it.
  defp scope_unsupported({:scoped, _}, tool), do: {:error, {:scope_unsupported, tool}}
  defp scope_unsupported(_role, _tool), do: :ok

  defp take_recent_jobs(jobs, opts) do
    jobs
    |> Enum.sort_by(& &1["submitted_at"], :desc)
    |> Enum.take(Keyword.get(opts, :limit, 50))
  end

  @doc "Concurrency limits and current load: running, running_by_backend, queued."
  def capacity(opts \\ []) do
    with :ok <- unsupported(opts, "capacity"), do: GenServer.call(jobs(opts), :capacity, @call)
  end

  @doc """
  Take a bounded snapshot of live jobs and retained terminal counts.
  Pass `:server` for a named instance and `:limit` to sample 1–50 active jobs
  (default 10). The default role is `:admin`. Invalid limits or roles return
  `{:error, :invalid_limit}` or `{:error, :invalid_role}`.
  """
  def monitor(opts \\ []) do
    with :ok <- scope_unsupported(role(opts), "monitor"), do: do_monitor(opts)
  end

  defp do_monitor(opts) do
    limit = Keyword.get(opts, :limit, 10)

    role = Keyword.get(opts, :role, :admin)

    cond do
      role not in [:admin, :runner] -> {:error, :invalid_role}
      not is_integer(limit) or limit not in 1..50 -> {:error, :invalid_limit}
      true -> GenServer.call(jobs(opts), {:monitor, role, limit}, @call)
    end
  end

  @doc """
  Read the admin job lifecycle feed for the named `:server`.

  Omit `:cursor` to get an admin monitor snapshot and a cursor captured together.
  Pass that cursor back to get `"changes"` in transition order, each with only
  `"id"`, `"status"` and the job's `"labels"`. The snapshot carries no labels:
  after a resync, read a job to learn its labels. Use the returned `"cursor"` to continue. When
  `"has_more"` is true, more changes were available at the time of the read.
  An empty page returns the same cursor.

  The cursor format is stable: `<epoch>:<position>`, where `epoch` is 32
  lowercase hex characters and `position` a decimal integer without leading
  zeros (at most 53 bytes, case-sensitive). Cursors of one epoch are ordered
  by position. A cursor from an epoch the server no longer holds gets a
  resync. Clients may store cursors durably; a cursor is valid only for the
  server instance that issued it. Use only cursors the server returned.

  `:limit` bounds the active jobs sampled in a snapshot or the changes in a
  page (1–50, default 10). The feed retains the last 256 transitions in memory.
  After a restart or retention overrun, the response contains
  `"resync_required" => true` and a fresh snapshot and cursor. Progress updates
  and removal of expired jobs do not produce changes.

  Pass `from: :oldest` instead of a cursor to read from the oldest
  transition the server still keeps in the current run: a page like any
  other (`"changes"`, `"cursor"`, `"has_more"`) plus `"complete"`, true when
  nothing has been dropped yet, so the page starts at the run's first
  transition (including jobs recovered as `"lost"`). Continue with the
  returned cursor. When `"complete"` is false, earlier transitions are gone:
  reconcile with `get_job/2` on the jobs you track and `list_jobs/1`.

  Returns `{:error, :invalid_limit}` for invalid limits,
  `{:error, :invalid_cursor}` for malformed or future cursors,
  `{:error, :invalid_from}` for a `:from` other than `:oldest` or one given
  with `:cursor`, and `{:error, :invalid_role}` for roles other than the
  default `:admin`.
  """
  def job_changes(opts \\ []) do
    with :ok <- scope_unsupported(role(opts), "job_changes"), do: do_job_changes(opts)
  end

  defp do_job_changes(opts) do
    limit = Keyword.get(opts, :limit, 10)

    cond do
      Keyword.get(opts, :role, :admin) != :admin ->
        {:error, :invalid_role}

      not is_integer(limit) or limit not in 1..50 ->
        {:error, :invalid_limit}

      Keyword.has_key?(opts, :from) and
          (opts[:from] != :oldest or Keyword.has_key?(opts, :cursor)) ->
        {:error, :invalid_from}

      true ->
        start = if opts[:from] == :oldest, do: :oldest, else: Keyword.fetch(opts, :cursor)
        GenServer.call(jobs(opts), {:job_changes, start, limit}, @call)
    end
  end

  @doc """
  Subscribe the calling process to the admin job lifecycle feed of the named
  `:server`: the push form of `job_changes/1`.

  Returns `{:ok, ref, %{"snapshot" => ..., "cursor" => ...}}`. The snapshot and
  cursor are taken together with the subscription, so no change falls between
  them. After that the caller receives one message per change, in transition
  order:

      {:job_change, ref, %{"id" => id, "status" => status, "labels" => labels, "cursor" => cursor}}

  `"cursor"` is the feed position after that change, usable with
  `job_changes/1` while it is within the last 256 transitions. Snapshot and
  change cursors have the stable format described in `job_changes/1` and
  may be stored. Changes are the
  same as in `job_changes/1`: progress updates and removal of expired jobs send
  nothing.

  `ref` is also the caller's monitor of the server's jobs process. If that
  process exits (the server stops or restarts), the caller gets
  `{:DOWN, ref, :process, pid, reason}` and the subscription is over. Subscribe
  again once the server is back for a fresh snapshot; its cursor has a new
  epoch, so a cursor from before reads as `"resync_required"` in
  `job_changes/1`.

  The server monitors the caller and drops the subscription when it exits.
  Messages queue in the caller's mailbox without limit; none are dropped.

  With `from: :oldest`, the reply also carries `"changes"`, every transition
  the server still keeps in the current run (at most 256), oldest first and
  ending at `"cursor"`, and `"complete"`, true when they start at the run's
  first transition. With the messages that follow, the caller holds one
  unbroken chain from the earliest point still kept. Without `:from`, the
  chain starts at the snapshot.

  `:limit` bounds the active jobs in the snapshot (1-50, default 10).
  Returns `{:error, :invalid_limit}`, `{:error, :invalid_from}` for a
  `:from` other than `:oldest`, or `{:error, :invalid_role}` for roles other
  than the default `:admin`. Exits with `{:noproc, _}` when the server is
  not running, like other calls.
  """
  def subscribe_job_changes(opts \\ []) do
    with :ok <- unsupported(opts, "subscribe_job_changes") do
      limit = Keyword.get(opts, :limit, 10)
      name = jobs(opts)

      cond do
        Keyword.get(opts, :role, :admin) != :admin ->
          {:error, :invalid_role}

        not is_integer(limit) or limit not in 1..50 ->
          {:error, :invalid_limit}

        Keyword.has_key?(opts, :from) and opts[:from] != :oldest ->
          {:error, :invalid_from}

        pid = GenServer.whereis(name) ->
          # The alias makes messages stop as soon as the monitor is removed.
          ref = Process.monitor(pid, alias: :demonitor)

          try do
            GenServer.call(
              pid,
              {:subscribe_changes, self(), ref, limit, Keyword.get(opts, :from, :now)},
              @call
            )
          catch
            :exit, reason ->
              # The call may still be handled after a timeout: drop the
              # subscription it would leave behind.
              Process.demonitor(ref, [:flush])
              GenServer.cast(pid, {:unsubscribe_changes, self(), ref})
              exit(reason)
          end

        true ->
          exit({:noproc, {GenServer, :call, [name, :subscribe_changes, 5_000]}})
      end
    end
  end

  @doc """
  End a subscription from `subscribe_job_changes/1`. Call it from the
  subscribing process. No change message arrives after it returns; messages
  already received stay in the mailbox. Unknown refs, and a server that is no
  longer running, return `:ok`.
  """
  def unsubscribe_job_changes(ref, opts \\ []) when is_reference(ref) do
    with :ok <- unsupported(opts, "unsubscribe_job_changes") do
      Process.demonitor(ref, [:flush])

      try do
        GenServer.call(jobs(opts), {:unsubscribe_changes, self(), ref}, @call)
      catch
        :exit, {:noproc, _} -> :ok
      end
    end
  end

  @doc "Cancel a queued job or interrupt a running one."
  def cancel(job_id, opts \\ []) do
    scope!(opts)

    msg =
      case role(opts, :actor) do
        :admin -> {:cancel, job_id}
        role -> {:cancel, job_id, role}
      end

    # Sent with its time: Jobs answers by the job store deadline measured from
    # here, inside this call's timeout.
    GenServer.call(jobs(opts), {:cancel_at, msg, System.monotonic_time(:millisecond)}, @call)
  end

  @doc """
  Return in-memory usage totals for settled jobs, broken down by agent, persona,
  and backend. The optional string filters `:agent`, `:persona`, and `:backend`
  apply together to every breakdown and the overall total.
  """
  def usage(opts \\ []) do
    with :ok <- scope_unsupported(role(opts), "usage"), do: do_usage(opts)
  end

  defp do_usage(opts) do
    opts = Keyword.delete(opts, :reachable)

    # A runner's totals leave out task agents it cannot reach. The manager is
    # asked only when there is usage of a task agent.
    case GenAgentServer.Usage.snapshot(usage_server(opts), opts) do
      :task_usage ->
        opts = Keyword.put(opts, :reachable, reachable_incarnations(opts))
        GenAgentServer.Usage.snapshot(usage_server(opts), opts)

      totals ->
        totals
    end
  end

  # ---------------------------------------------------------------- tasks

  @doc """
  Experimental. Record a task, start its agent `task-<id>` from `:persona`
  (required) and submit `prompt` to it, followed by a line naming the task id
  and the report tool (`:task_report_tool`, default `task_update`).
  Returns `{:ok, task}`.

  Options: `:owner` (`"main"`), `:tags`, `:priority` (`"normal"`, `"important"`
  or `"can_wait"`), `:provider` and `:role` (stored hints), `:parent_id`,
  `:idempotency_key` (the same request returns the existing task, a different
  one is `{:error, :idempotency_conflict}`), `:options` (agent option
  overrides), `:runner_access` (false; lets runner clients, and so a worker
  holding the runner token, reach the task agent) and `:labels`.

  `:labels` are the task agent's labels, set when it starts, so every job of
  the task carries them from the first one, as with `start_agent/2`. They are
  validated as agent labels (`{:error, {:invalid_labels, reason}}` before
  anything is recorded), and part of the request an `:idempotency_key`
  compares. The task keeps the labels given at start and returns them (`%{}`
  for tasks from before labels); `update_agent/2` on the task agent changes
  its labels and those of later jobs, not the task's. Unlike a run agent's, a
  task agent's labels can match a scope's `agent_labels` selector, since only
  an admin starts tasks; the agent still needs `:runner_access` to be
  reached.
  """
  def task_start(title, prompt, opts \\ []) do
    with :ok <- unsupported(opts, "task_start") do
      keys = ~w(persona owner tags priority provider role parent_id idempotency_key options
                runner_access labels)a

      # Labels are checked as agent labels here, so a malformed value is
      # `{:invalid_labels, _}` as on `start_agent/2`, not a plain-data error.
      with :ok <- task_labels(opts) do
        input = opts |> task_input(keys) |> Map.merge(%{title: title, prompt: prompt})
        task_call(input, &{:start, &1}, opts)
      end
    end
  end

  defp task_labels(opts) do
    case Keyword.fetch(opts, :labels) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, labels} -> GenAgentServer.Labels.validate(string_keys(labels))
    end
  end

  @doc """
  Experimental. A task with its latest job's summary (`"job"`) and its last 10
  events. With `role: :runner`, only tasks whose agent runners may reach, and
  without their free text.
  """
  def task_get(task_id, opts \\ []) do
    with :ok <- unsupported(opts, "task_get") do
      role = task_role(opts[:role])
      task_call(%{task_id: task_id}, &{:get, &1["task_id"], role}, opts)
    end
  end

  @doc """
  Experimental. Compact task rows, most recently updated first. Filters:
  `:state`, `:tag`, `:owner`, `:updated_since` (ISO 8601) and `:limit`
  (1–200, default 50). `role: :runner` as in `task_get/2`.
  """
  def task_list(opts \\ []) do
    with :ok <- unsupported(opts, "task_list") do
      input = task_input(opts, [:state, :tag, :owner, :updated_since, :limit])
      role = task_role(opts[:role])
      task_call(input, &{:list, &1, role}, opts)
    end
  end

  @doc """
  Experimental. The worker's report on its task: `:state` (`"working"`,
  `"needs_input"`, `"ready_for_review"` or `"stopped"`), `:report`, `:question`,
  `:options` (the answers offered) and `:outputs` (`[%{label, url}]`).

  Who may report:

    * `report_key: key` is the key in the closing line of the worker's
      prompt. Runner and scoped callers must give it; admin callers may leave
      it out. A key that is given must be the task's, whoever gives it, and
      one that is not a string of 1 to 128 bytes is `invalid_task`. A task
      started before report keys has none and keeps the rules below alone.
    * `actor: :runner` limits this to tasks whose agent runners may reach.
    * `scope: scope` (a `GenAgentServer.Scope`) limits it to tasks whose
      agent the scope reaches (its `agents` or `agent_labels`, with
      `runner_access`), on the agent's current launch. With the scope's
      `session_agent` set, only that agent's task.
    * `session_agent: name` limits any caller to the task whose agent is
      `name`, on that task's own launch of it: for an in-VM caller that knows
      which agent is calling. `nil` is refused rather than read as no limit.

  A task the caller may not report on is `{:error, {:unknown_task, id}}`. A
  caller limited to its session agent's task gets `parent_id` as `nil`. The
  caller's reach is read once, at the start of the update. `scope:` must be a
  `GenAgentServer.Scope` or `nil`.
  """
  def task_update(task_id, opts) do
    scope!(opts)

    case opts[:scope] do
      nil -> do_task_update(task_id, opts, task_role(opts[:actor]))
      %Scope{} = scope -> do_task_update(task_id, opts, {:scoped, scope})
    end
  end

  # Any field that repeats the caller's key loses it here, so the key never
  # travels in the request.
  defp scrub_key(text, key) when is_binary(text), do: String.replace(text, key, "[redacted]")
  defp scrub_key(list, key) when is_list(list), do: Enum.map(list, &scrub_key(&1, key))

  defp scrub_key(%{} = map, key) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {scrub_key(k, key), scrub_key(v, key)} end)

  defp scrub_key(other, _key), do: other

  defp do_task_update(task_id, opts, role) do
    input = task_input(opts, [:state, :report, :question, :options, :outputs])

    # Both the option and the scope's binding apply when both are given.
    bound = if match?(%Scope{}, opts[:scope]), do: opts[:scope].session_agent
    # Given as nil, the option would silently mean no limit: refused.
    given = if Keyword.has_key?(opts, :session_agent), do: [opts[:session_agent]], else: []
    sessions = given ++ if(is_nil(bound), do: [], else: [bound])

    # The key is hashed here, so the task process (and its crash reports)
    # never holds it.
    key = opts[:report_key]

    cond do
      not Enum.all?(sessions, &is_binary/1) ->
        {:error, {:invalid_task, "session_agent must be an agent name"}}

      not (is_nil(key) or (is_binary(key) and byte_size(key) in 1..128)) ->
        {:error, {:invalid_task, "report_key must be the key from the task's prompt"}}

      true ->
        input =
          if key,
            do:
              input
              |> scrub_key(key)
              |> Map.put(:report_key_hash, GenAgentServer.Tasks.key_hash(key)),
            else: input

        server = instance(opts)

        # The Manager lookups run here, in the caller's process, as the
        # message is built: a stalled Manager holds up this caller only.
        message = &task_update_message(&1, role, sessions, server)

        # The scope is in the message's role; task_call refuses one in opts.
        task_call(Map.put(input, :task_id, task_id), message, Keyword.delete(opts, :scope))
    end
  end

  defp task_update_message(%{"task_id" => id} = attrs, role, sessions, server)
       when is_binary(id) do
    with {:ok, lookups} <- GenAgentServer.Tasks.update_lookups(role, sessions, server),
         do: {:update, id, Map.delete(attrs, "task_id"), role, sessions, lookups}
  end

  defp task_update_message(attrs, _role, _sessions, _server),
    do: {:error, {:unknown_task, attrs["task_id"]}}

  @doc """
  Experimental. While the task's job is unfinished, send `text` with
  `message/3` and return its route. Otherwise submit it as the next prompt
  (route `"prompt"`), which clears the question. Option `:from`.

  Option `:expected_question` makes `text` an answer to that question: the
  task's current question must equal it exactly (the text `task_get/2`
  returns), or nothing is sent and the result is
  `{:error, :question_changed}`. A task with no current question never
  matches. The check and the send happen in one call of the task process,
  so a worker report that lands in between cannot let the answer reach a
  newer question. Such an answer joins the running turn or becomes the next
  prompt; it is never queued for a hook or a later turn (then
  `{:error, {:delivery_failed, agent, :not_live}}`, nothing sent). `nil`
  means no check.
  """
  def task_message(task_id, text, opts \\ []) do
    with :ok <- unsupported(opts, "task_message") do
      input = %{
        task_id: task_id,
        text: text,
        from: opts[:from],
        expected_question: opts[:expected_question]
      }

      task_call(
        input,
        &{:message, &1["task_id"], &1["text"], &1["from"], &1["expected_question"]},
        opts
      )
    end
  end

  @doc "Experimental. Cancel the task's job and mark it stopped. Option `:reason`."
  def task_stop(task_id, opts \\ []) do
    with :ok <- unsupported(opts, "task_stop") do
      input = %{task_id: task_id, reason: opts[:reason]}
      task_call(input, &{:stop, &1["task_id"], &1["reason"]}, opts)
    end
  end

  @doc """
  Experimental. Close a task as `"done"` or `"dropped"`: cancel its job, stop its
  agent. A closed task accepts no further changes. Option `:note`.
  """
  def task_close(task_id, outcome, opts \\ []) do
    with :ok <- unsupported(opts, "task_close"),
         do: close_task_call(%{task_id: task_id, outcome: outcome, note: opts[:note]}, opts)
  end

  defp close_task_call(input, opts) do
    deadline = System.monotonic_time(:millisecond) + @task_call
    # The acknowledgement can arrive before task_call returns. A reply alias
    # delivers it once and drops late acknowledgements if the caller times out.
    ack = Process.alias([:reply])

    try do
      case task_call(input, &{:close, &1["task_id"], &1["outcome"], &1["note"], ack}, opts) do
        {:closing, result} -> await_task_close(input.task_id, ack, result, deadline)
        error -> error
      end
    after
      Process.unalias(ack)

      receive do
        {:task_close_ack, ^ack} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp await_task_close(task_id, ack, result, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:task_close_ack, ^ack} -> result
    after
      remaining ->
        exit({:timeout, {__MODULE__, :task_close, [task_id]}})
    end
  end

  @doc """
  Experimental, admin only. Without `:cursor`, a snapshot of open tasks and the
  cursor taken together. With it, the events after it in order. Filters
  `:owner` and `:tag`; `:limit` bounds the events (1–200, default 50). The
  cursor stays valid across restarts when the store is durable.
  """
  def task_changes(opts \\ []) do
    with :ok <- unsupported(opts, "task_changes") do
      if Keyword.get(opts, :role, :admin) == :admin,
        do: task_call(task_input(opts, [:cursor, :owner, :tag, :limit]), &{:changes, &1}, opts),
        else: {:error, :invalid_role}
    end
  end

  defp task_input(opts, keys), do: opts |> Keyword.take(keys) |> Map.new()

  defp task_role(:runner), do: :runner
  defp task_role(_), do: :admin

  # `message` is built from the input once it is known to be plain data.
  # A scope reaches the task process only inside a message's role
  # (`task_update/2`); one left in `opts` is refused here, whatever the caller.
  defp task_call(input, message, opts) do
    name = Module.concat(instance(opts), Tasks)

    with :ok <- unsupported(opts, "task_*") do
      if Process.whereis(name) do
        with {:ok, attrs} <- GenAgentServer.Tasks.input(input),
             do: call_tasks(name, message.(attrs))
      else
        {:error, :tasks_disabled}
      end
    end
  end

  # By name, since building the message can take a while (an update's Manager
  # lookups) and the process may restart meanwhile.
  defp call_tasks(_name, {:error, _} = error), do: error

  defp call_tasks(name, message) do
    GenServer.call(name, message, @task_call)
  catch
    :exit, {:noproc, _} -> {:error, :server_unavailable}
  end

  # -------------------------------------------------------------- helpers

  defp job_view(name) when is_atom(name), do: {:ok, :full}
  defp job_view(opts), do: GenAgentServer.JobView.parse(Keyword.get(opts, :view, :full))

  defp instance(opts) when is_list(opts), do: Keyword.get(opts, :server, @default)
  defp instance(name) when is_atom(name), do: name
  defp manager(opts), do: Module.concat(instance(opts), Manager)
  defp jobs(opts), do: Module.concat(instance(opts), Jobs)
  defp usage_server(opts), do: Module.concat(instance(opts), Usage)
  defp hooks_server(opts), do: Module.concat(instance(opts), Hooks)

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(v), do: v

  # Label maps from Elixir callers may use atom keys, as `update_agent/3`
  # already accepts through `stringify/1`.
  defp string_keys(labels) when is_map(labels),
    do: Map.new(labels, fn {k, v} -> {if(is_atom(k), do: Atom.to_string(k), else: k), v} end)

  defp string_keys(labels), do: labels
end
