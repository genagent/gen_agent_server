defmodule GenAgentServer.Manager do
  # How long agents left by a previous manager get to stop before they are killed.
  @previous_agents_shutdown_ms 5_000
  @moduledoc false
  # Owns personas and agents. Persists both through the configured store,
  # starts agents with their backend session resumed, monitors them, and
  # restarts crashed agents (GenAgent's own children are :temporary).
  use GenServer
  require Logger

  alias GenAgentServer.{Backends, Labels, Persona, Scope}
  alias GenAgentServer.Store.Writer

  @name_re ~r/^[a-z][a-z0-9_-]{0,47}$/
  @restart_window_ms 60_000
  @max_restarts 3
  @retirement_retry_ms 1_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  def incarnation_table(name), do: :ets.whereis(incarnation_table_name(name))

  def current_incarnation(table, name) do
    {:ok, :ets.lookup_element(table, name, 2, nil)}
  rescue
    ArgumentError -> {:error, :server_unavailable}
  end

  def task_agent_ready(manager, name, incarnation) do
    case current_incarnation(incarnation_table(manager), {:pending_task_agent, name}) do
      {:ok, ^incarnation} when is_binary(incarnation) -> {:error, :server_unavailable}
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp incarnation_table_name(name), do: Module.concat(name, Incarnations)

  @impl true
  def init(opts) do
    backends = Backends.registry(Keyword.get(opts, :backends, %{}))

    for {name, spec} <- backends, not Backends.scrubs_env?(spec) do
      Logger.warning(
        "gen_agent_server: backend #{inspect(name)} has no env option, so the server cannot " <>
          "scrub its credentials from agents of that backend: they inherit the server environment"
      )
    end

    {:ok, nil, {:continue, {:load, opts, backends}}}
  end

  @impl true
  def code_change(_old, %{store: _} = s, _extra) do
    # A live Manager keeps its existing store handle until it restarts.
    {:ok, Map.merge(s, %{store_writer: nil, session_writes: %{}, session_reads: []})}
  end

  def code_change(_old, s, _extra), do: {:ok, s}

  @impl true
  def handle_continue({:load, opts, backends}, nil) do
    store_writer = store_writer(opts)

    {legacy_store, saved} = load_store(store_writer, opts[:store])

    seeds = Keyword.get(opts, :agents, %{})
    deleted_seeds = saved["deleted_agent_seeds"] || []
    definitions = Map.merge(Map.drop(seeds, deleted_seeds), saved["agents"] || %{})
    incarnations = Map.take(saved["agent_incarnations"] || %{}, Map.keys(definitions))

    tasks = opts[:tasks]

    # Tasks verifies the recorded incarnation before these agents are launched.
    {pending_task_agents, definitions} =
      if tasks do
        Map.split_with(definitions, fn
          {<<"task-", _::binary>> = name, %{"task" => true}} ->
            is_binary(incarnations[name])

          _ ->
            false
        end)
      else
        {%{}, definitions}
      end

    state = %{
      store_writer: store_writer,
      backends: backends,
      base: Keyword.get(opts, :base, %{}),
      scrub_env: Keyword.get(opts, :scrub_env, []),
      # Provider hook wiring (url, token_file, command) and the process that
      # holds hooks agents' inboxes; see GenAgentServer.Hooks.
      hooks: Map.new(Keyword.get(opts, :hooks, [])),
      hooks_server: Keyword.get(opts, :hooks_server),
      max_agents: Keyword.get(opts, :max_agents, 32),
      max_ephemeral: Keyword.get(opts, :max_ephemeral, 256),
      personas: Map.merge(Keyword.get(opts, :personas, %{}), saved["personas"] || %{}),
      agents: %{},
      tasks: tasks,
      pending_task_agents: pending_task_agents,
      quarantined: %{},
      seed_names: MapSet.new(Map.keys(seeds)),
      deleted_seeds: deleted_seeds,
      ephemeral: %{},
      pids: %{},
      active_backends: %{},
      # The launch token of each running agent; see apply_session/6.
      launches: %{},
      monitors: %{},
      restarts: %{},
      crashed: MapSet.new(),
      # A fresh id per agent definition: kept across crash restarts and
      # updates, new when a name is stopped and created again.
      incarnations: incarnations,
      incarnation_table:
        :ets.new(incarnation_table_name(Keyword.fetch!(opts, :name)), [
          :named_table,
          :protected,
          read_concurrency: true
        ]),
      # Also kept for tasks, which are bound to the agent they created.
      retain_incarnations:
        match?({mod, _} when mod != GenAgentServer.JobStore.Memory, opts[:job_store]) or
          opts[:task_store] != nil or Map.has_key?(saved, "agent_incarnations"),
      retirement_save_pending: false,
      session_writes: %{},
      session_reads: [],
      # Bumped by every successful agent_update, which replaces the running
      # agent. Queued runner jobs are bound to the revision they were admitted
      # under.
      revisions: %{},
      # The Jobs process, which gets {:agent_target, ...} pushes, and a counter
      # that orders them against lookups.
      listener: nil,
      requests: %{},
      seq: 0,
      # The server's own agent supervisor and prompt-task supervisor, so
      # agents stop with the server. Without them (a manager started on its
      # own) agents go under GenAgent's global supervisor.
      agent_supervisor: Keyword.get(opts, :agent_supervisor),
      agent_task_supervisor: Keyword.get(opts, :agent_task_supervisor)
    }

    :ets.insert(
      state.incarnation_table,
      for({name, _} <- pending_task_agents, do: {{:pending_task_agent, name}, incarnations[name]})
    )

    # Hooks outlives a manager crash (rest_for_one): forget the previous
    # manager's agents before any launch registers new ones, so no inbox
    # stays reachable for an agent this manager does not know.
    if state.hooks_server, do: GenAgentServer.Hooks.reset(state.hooks_server)

    # The agent supervisor outlives a manager crash too (rest_for_one): stop
    # the previous manager's agents, so boot relaunches them from their saved
    # sessions instead of finding the names taken.
    stop_previous_agents(state)

    state = if legacy_store, do: Map.put(state, :store, legacy_store), else: state
    {:noreply, state, {:continue, {:boot, definitions}}}
  end

  def handle_continue({:boot, definitions}, s) do
    s = migrate_personas(s)
    s = Enum.reduce(definitions, s, fn {name, attrs}, acc -> boot_agent(acc, name, attrs) end)
    if s.store_writer, do: Writer.save_at_boot(s.store_writer, snapshot(s)), else: save(s)
    active_incarnations = Map.drop(s.incarnations, Map.keys(s.pending_task_agents))
    :ets.insert(s.incarnation_table, Map.to_list(active_incarnations))
    {:noreply, s}
  end

  defp store_writer(opts) do
    case {Keyword.fetch(opts, :store_writer), opts[:store]} do
      {{:ok, name}, _} ->
        name

      {:error, {mod, _} = store} when mod != GenAgentServer.Store.Memory ->
        {:ok, writer} = Writer.start_link(store: store)
        writer

      _ ->
        nil
    end
  end

  defp load_store(nil, {mod, args}) when mod != GenAgentServer.Store.Memory do
    {:ok, ref} = mod.init(args)
    {:ok, saved} = mod.load(ref)
    {{mod, ref}, saved}
  end

  defp load_store(writer, _store) do
    {:ok, saved} = Writer.load(writer)
    {nil, saved}
  end

  defp boot_agent(s, name, attrs) do
    # A saved definition cannot claim a run marker or a principal's reach.
    attrs = if is_map(attrs), do: Map.drop(attrs, ["principal", "run"]), else: attrs

    with {:ok, spec} <- normalize_spec(name, attrs),
         :ok <- valid_labels(spec),
         spec = migrate_agent(s, name, spec),
         {:ok, running, spec} <-
           launch(name, spec, put_in(s.incarnations[name], s.incarnations[name] || random_id(6))) do
      Logger.info(
        "gen_agent_server: started #{name} (session #{GenAgentServer.PublicError.log_label(spec["session_id"] || "new")})"
      )

      store_spec(running, name, spec)
    else
      {:error, reason} ->
        reason = GenAgentServer.PublicError.describe(reason)

        Logger.error(
          "gen_agent_server: invalid agent seed #{GenAgentServer.PublicError.log_label(name)}: #{reason}"
        )

        put_in(s.quarantined[name], %{definition: attrs, reason: reason})
    end
  end

  # ---------------------------------------------------------------- personas
  @impl true
  def handle_call(:backends, _f, s), do: {:reply, Map.keys(s.backends), s}

  def handle_call({:backend_spec, name}, _f, s), do: {:reply, Map.fetch(s.backends, name), s}

  def handle_call(:persona_list, f, s), do: handle_call({:persona_list, :admin}, f, s)

  def handle_call({:persona_list, role}, _f, s) do
    personas =
      Map.new(s.personas, fn {name, persona} ->
        {name, describe_persona(s, name, persona, role)}
      end)

    {:reply, personas, s}
  end

  def handle_call({:persona_get, n}, f, s), do: handle_call({:persona_get, n, :admin}, f, s)

  def handle_call({:persona_get, n, role}, _f, s) do
    case Map.fetch(s.personas, n) do
      {:ok, persona} -> {:reply, {:ok, describe_persona(s, n, persona, role)}, s}
      :error -> {:reply, {:error, {:unknown_persona, n}}, s}
    end
  end

  def handle_call({:persona_put, n, attrs}, from, s) do
    persona =
      attrs
      |> Map.take(["description", "backend", "options", "extends"])
      |> Map.reject(fn {k, v} -> k == "extends" and is_nil(v) end)
      |> Map.put_new("options", %{})

    with :ok <- valid_name(n),
         :ok <- object(persona["options"]),
         {:ok, options} <-
           restore_redacted(persona["options"], get_in(s.personas, [n, "options"])),
         persona = %{persona | "options" => options},
         personas = Map.put(s.personas, n, persona),
         :ok <- valid_extends(persona),
         {:ok, merged} <- Persona.effective(personas, n),
         :ok <- descendants_within_depth(personas, n),
         {:ok, _} <- validate(s, merged, %{}),
         :ok <- valid_descendants(s, personas, n) do
      s = put_in(s.personas[n], persona)
      reply_after_save(s, from, {:ok, %{"persona" => n, "agents_using" => agents_using(s, n)}})
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:persona_delete, n}, from, s) do
    users = %{"agents" => agents_using(s, n), "personas" => personas_extending(s, n)}

    cond do
      not Map.has_key?(s.personas, n) ->
        {:reply, {:error, {:unknown_persona, n}}, s}

      users != %{"agents" => [], "personas" => []} ->
        {:reply, {:error, {:persona_in_use, users}}, s}

      true ->
        s = %{s | personas: Map.delete(s.personas, n)}
        reply_after_save(s, from, :ok)
    end
  end

  # ------------------------------------------------------------------ agents
  def handle_call({:agent_start, n, attrs}, from, s) do
    ephemeral? = attrs["ephemeral"] == true
    n = if ephemeral? and is_nil(n), do: "run-" <> random_id(4), else: n
    # A task chooses its agent's incarnation, so that it can record it first.
    task = attrs["incarnation"]

    with :ok <- valid_flag(attrs),
         :ok <- no_placeholders(attrs["options"]),
         {:ok, spec} <-
           normalize_spec(
             n,
             attrs
             |> Map.take(["persona", "backend", "options", "labels", "principal", "run"])
             |> Map.reject(fn {k, v} -> k == "labels" and is_nil(v) end)
             |> Map.put("runner_access", attrs["runner_access"] == true)
             |> Map.merge(if task, do: %{"task" => true}, else: %{})
           ),
         :ok <- valid_labels(spec),
         :ok <- if(known?(s, n), do: {:error, {:already_exists, n}}, else: :ok),
         :ok <- capacity(s, ephemeral?),
         {:ok, s, spec} <-
           launch(n, spec, put_in(s.incarnations[n], task || random_id(6))) do
      s = if ephemeral?, do: put_in(s.ephemeral[n], spec), else: put_in(s.agents[n], spec)
      s = notify(s, n)
      if ephemeral?, do: {:reply, {:ok, n}, s}, else: reply_after_save(s, from, {:ok, n})
    else
      e -> {:reply, e, s}
    end
  end

  # Changing only labels touches no running state: the agent is not restarted,
  # its revision is kept, and it may be busy. A quarantined definition keeps
  # its new labels and stays quarantined.
  def handle_call({:agent_update, n, %{"labels" => changes} = all}, from, s)
      when map_size(all) == 1 and not is_nil(changes) do
    if is_map_key(s.quarantined, n) do
      definition = s.quarantined[n].definition

      with true <- is_map(definition) || {:error, :agent_spec_must_be_an_object},
           {:ok, labels} <- Labels.merge(definition["labels"], changes) do
        s = put_in(s.quarantined[n].definition, Map.put(definition, "labels", labels))
        # The reason stays until the agent is reactivated: other parts of
        # the definition may still be invalid.
        reply_after_save(s, from, {:ok, invalid_summary(n, s.quarantined[n], :admin)})
      else
        e -> {:reply, e, s}
      end
    else
      with {:ok, spec} <- fetch_spec(s, n),
           {:ok, labels} <- Labels.merge(spec["labels"], changes) do
        spec = Map.put(spec, "labels", labels)
        s = store_spec(s, n, spec)
        reply = {:ok, describe(s, n, spec)}
        # Jobs holds the labels in its target, for scopes that select by them.
        reply_after_save_if_kept(notify(s, n), n, from, reply)
      else
        e -> {:reply, e, s}
      end
    end
  end

  # Repair of a quarantined (invalid) definition: apply the changes, validate
  # and launch. On success the agent is active again; otherwise it stays
  # quarantined and unchanged. Fixing its persona and sending an empty update
  # reactivates it the same way.
  def handle_call({:agent_update, n, changes}, from, s) when is_map_key(s.quarantined, n) do
    definition = s.quarantined[n].definition

    definition =
      if is_map(definition) and not is_map(definition["options"]) and
           changes["replace_options"] == true,
         do: Map.put(definition, "options", %{}),
         else: definition

    with {:ok, spec} <- normalize_spec(n, definition),
         :ok <- valid_flag(changes),
         :ok <- object(changes["options"] || %{}),
         {:ok, incoming} <- restore_redacted(changes["options"] || %{}, spec["options"]),
         {:ok, new} <- apply_changes(spec, changes, incoming) do
      new = if changes["reset_session"] == true, do: %{new | "session_id" => nil}, else: new

      case launch(n, new, put_in(s.incarnations[n], s.incarnations[n] || random_id(6))) do
        {:ok, s, new} ->
          s = %{s | quarantined: Map.delete(s.quarantined, n)}
          s = put_in(s.agents[n], new)
          reply = {:ok, describe(s, n, new)}

          Logger.info(
            "gen_agent_server: repaired and reactivated #{GenAgentServer.PublicError.log_label(n)}"
          )

          reply_after_save(notify(s, n), from, reply)

        {:error, _} = e ->
          {:reply, e, s}
      end
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:agent_update, n, changes}, from, s) do
    # Commit any session change the running agent has already reported, and
    # persist it now: whether the update then validates, launches or rolls
    # back must not decide if a confirmed clear reaches the disk.
    before = session_of(s, n)
    s = drain_sessions(s, n)
    {s, session_saved?} = persist_session_change(s, n, before)
    session_saved? = session_saved? or is_map_key(s.session_writes, n)

    with {:ok, spec} <- fetch_spec(s, n),
         :ok <- object(changes["options"] || %{}),
         {:ok, incoming} <- restore_redacted(changes["options"] || %{}, spec["options"]),
         :ok <- valid_flag(changes),
         {:ok, new} <- apply_changes(spec, changes, incoming),
         :ok <- idle_or_forced(s, n, changes["force"]) do
      # `launch` drops a session issued by another backend. An agent that has not
      # launched since backends were recorded gets its current one as the issuer.
      {old_backend, _} = resolve(s, spec)
      new = Map.put_new(new, "session_backend", old_backend)
      new = if changes["reset_session"] == true, do: %{new | "session_id" => nil}, else: new

      case resolve_opts(s, new, n) do
        {:ok, _} ->
          old_launch = s.launches[n]
          stopped = halt(n, s)

          halted = final_drain(stopped, n, old_launch)
          {halted, _saved?} = persist_session_change(halted, n, session_of(stopped, n))

          # The drains may have advanced or cleared the stored session: build
          # the replacement's resume target from what is stored now.
          {:ok, current} = fetch_spec(halted, n)

          new =
            if changes["reset_session"] == true,
              do: new,
              else: %{new | "session_id" => current["session_id"]}

          case launch(n, new, halted) do
            {:ok, s, new} ->
              s = %{s | revisions: Map.update(s.revisions, n, 1, &(&1 + 1))}
              s = store_spec(s, n, new)
              reply = {:ok, describe(s, n, new)}
              reply_after_replacement(notify(s, n), n, from, reply, current["session_id"])

            {:error, _} = e ->
              # Keep the agent on its old definition if the new one failed; any
              # session change the drains confirmed is already saved.
              s = relaunch(n, current, halted)
              reply_after_writes(notify(s, n), from, e, Map.has_key?(s.agents, n))
          end

        {:error, _} = e ->
          reply_after_writes(notify(s, n), from, e, session_saved?)
      end
    else
      e -> reply_after_writes(s, from, e, session_saved?)
    end
  end

  # Stops `n` only while it is still the incarnation the caller knows.
  def handle_call({:agent_stop, n, inc}, from, s), do: retire_agent(s, n, inc, from)

  def handle_call({:incarnation, n}, _f, s), do: {:reply, s.incarnations[n], s}

  # The agents a runner may reach now, each with its incarnation.
  # The agents a scoped principal reaches now, each with its incarnation.
  def handle_call({:scoped_incarnations, %Scope{} = scope}, _f, s) do
    quarantined = for {n, entry} <- s.quarantined, do: {n, entry.definition}
    specs = Enum.concat([s.agents, s.ephemeral, quarantined])

    reachable =
      for {n, spec} <- specs,
          is_map(spec),
          Scope.reaches?(scope, n, spec),
          into: %{},
          do: {n, s.incarnations[n]}

    {:reply, reachable, s}
  end

  def handle_call(:runner_incarnations, _f, s) do
    quarantined = for {n, entry} <- s.quarantined, do: {n, entry.definition}
    specs = Enum.concat([s.agents, s.ephemeral, quarantined])

    reachable =
      for {n, spec} <- specs, runner_access?(spec), into: %{}, do: {n, s.incarnations[n]}

    {:reply, reachable, s}
  end

  def handle_call({:agent_stop, n}, from, s), do: stop_agent(s, n, from, :regular)

  def handle_call({:agent_get, n}, f, s), do: handle_call({:agent_get, n, :admin}, f, s)

  # A runner cannot tell an agent it may not reach from one that does not exist.
  def handle_call({:agent_get, n, :runner}, from, s) do
    cond do
      is_map_key(s.quarantined, n) and runner_access?(s.quarantined[n].definition) ->
        {:reply, {:ok, invalid_summary(n, s.quarantined[n], :runner)}, s}

      match?({:ok, spec} when is_map(spec), fetch_spec(s, n)) and
          runner_access?(elem(fetch_spec(s, n), 1)) ->
        {:ok, spec} = fetch_spec(s, n)

        reply_after_sessions(s, from, {:ok, describe(s, n, spec, :runner)}, [n])

      true ->
        {:reply, {:error, {:unknown_agent, n}}, s}
    end
  end

  def handle_call({:agent_get, n, {:scoped, scope}}, from, s) do
    cond do
      is_map_key(s.quarantined, n) and is_map(s.quarantined[n].definition) and
          Scope.reaches?(scope, n, s.quarantined[n].definition) ->
        {:reply, {:ok, invalid_summary(n, s.quarantined[n], :runner)}, s}

      match?({:ok, _}, fetch_spec(s, n)) and Scope.reaches?(scope, n, elem(fetch_spec(s, n), 1)) ->
        {:ok, spec} = fetch_spec(s, n)

        reply_after_sessions(s, from, {:ok, describe(s, n, spec, :runner)}, [n])

      true ->
        {:reply, {:error, {:unknown_agent, n}}, s}
    end
  end

  def handle_call({:agent_get, n, role}, _f, s) when is_map_key(s.quarantined, n),
    do: {:reply, {:ok, invalid_summary(n, s.quarantined[n], role)}, s}

  def handle_call({:agent_get, n, role}, from, s) do
    case fetch_spec(s, n) do
      {:ok, spec} ->
        reply_after_sessions(s, from, {:ok, describe(s, n, spec, role)}, [n])

      e ->
        {:reply, e, s}
    end
  end

  def handle_call(:agent_list, f, s), do: handle_call({:agent_list, :admin, %{}}, f, s)
  def handle_call({:agent_list, role}, f, s), do: handle_call({:agent_list, role, %{}}, f, s)

  def handle_call({:agent_list, role, filter}, from, s) do
    reach? = fn n, spec ->
      case role do
        :runner -> runner_access?(spec)
        {:scoped, scope} -> is_map(spec) and Scope.reaches?(scope, n, spec)
        _ -> true
      end
    end

    visible? = fn n, spec -> reach?.(n, spec) and Labels.matches?(Labels.of(spec), filter) end
    all = Map.merge(s.agents, s.ephemeral)

    active =
      for {n, spec} <- all, visible?.(n, spec), do: summary(s, n, spec)

    invalid =
      for {n, entry} <- s.quarantined,
          visible?.(n, entry.definition),
          do: invalid_summary(n, entry, base_role(role))

    reply = Enum.sort_by(active ++ invalid, & &1["name"])
    reply_after_sessions(s, from, reply, Enum.map(active, & &1["name"]))
  end

  def handle_call({:whereis, n}, _f, s), do: {:reply, Map.get(s.pids, n), s}

  # For a runner the pid is returned only if the agent is runner-reachable now;
  # acting on that pid binds the operation to the instance that was checked.
  def handle_call({:whereis, n, {:scoped, scope}}, _f, s) do
    reply =
      case fetch_spec(s, n) do
        {:ok, spec} -> if Scope.reaches?(scope, n, spec), do: Map.get(s.pids, n)
        _ -> nil
      end

    {:reply, reply, s}
  end

  def handle_call({:task_agent?, n}, _f, s),
    do: {:reply, match?({:ok, %{"task" => true}}, fetch_spec(s, n)), s}

  # For notify and message: a task agent is steered by admins only (its
  # session holds the task's report key), though runners may reach it.
  def handle_call({:whereis, n, role, :steer}, f, s) do
    case fetch_spec(s, n) do
      {:ok, %{"task" => true}} -> {:reply, nil, s}
      _ -> handle_call({:whereis, n, role}, f, s)
    end
  end

  def handle_call({:whereis, n, :runner}, _f, s) do
    reply =
      case fetch_spec(s, n) do
        {:ok, spec} -> if runner_access?(spec), do: Map.get(s.pids, n)
        _ -> nil
      end

    {:reply, reply, s}
  end

  # Jobs subscribes once and gets every known agent's target; after that the
  # manager pushes changes, so Jobs never blocks on the manager to dispatch.
  # A run agent, with the incarnation its creator must dispose of on failure.
  def handle_call({:agent_start_run, attrs}, f, s) do
    {runner?, attrs} = Map.pop(attrs, "runner")
    {scope, attrs} = Map.pop(attrs, "scope")
    runner? = runner? == true or match?(%Scope{}, scope)

    # Runner clients are checked here, in the operation that resolves the
    # persona and launches, against the raw override keys (an explicit null
    # is still a key).
    # The throwaway agent of a runner's own run is reachable by runners.
    attrs = if runner? == true, do: Map.put(attrs, "runner_access", true), else: attrs
    # A scoped principal's run agent is reachable by that principal only.
    attrs = if scope, do: Map.put(attrs, "principal", scope.name), else: attrs
    # Marks a run agent, whose labels a scope's label selector must not match:
    # its caller chose them, so they cannot grant another principal reach.
    attrs = Map.put(attrs, "run", true)

    start = fn ->
      with :ok <- if(runner? == true, do: runner_policy(s, attrs), else: :ok),
           :ok <- scope_policy(scope, attrs),
           {:reply, {:ok, n}, s} <-
             handle_call({:agent_start, nil, Map.put(attrs, "ephemeral", true)}, f, s) do
        {:reply, {:ok, n, s.incarnations[n]}, s}
      else
        {:error, _} = e -> {:reply, e, s}
        other -> other
      end
    end

    # A runner's validation errors are tagged by origin (server or backend) so
    # the MCP layer can avoid passing backend text on.
    if runner? == true, do: Backends.with_tagged_errors(start), else: start.()
  end

  def handle_call({:job_target, n}, _f, s) do
    case fetch_spec(s, n) do
      {:ok, spec} -> {:reply, target(s, n, spec), s}
      _ -> {:reply, nil, s}
    end
  end

  # Disposal of a run agent once its job ends: only the incarnation the job
  # ran on, never a later agent that reused the name.
  def handle_call({:agent_dispose, n, inc}, _f, s) do
    if Map.has_key?(s.ephemeral, n) and s.incarnations[n] == inc do
      :ets.delete(s.incarnation_table, n)
      s = halt(n, s)
      disable_hooks(s, n)

      s = %{
        s
        | ephemeral: Map.delete(s.ephemeral, n),
          crashed: MapSet.delete(s.crashed, n),
          restarts: Map.delete(s.restarts, n),
          incarnations: Map.delete(s.incarnations, n)
      }

      {:reply, :ok, notify(s, n)}
    else
      {:reply, {:error, :not_this_incarnation}, s}
    end
  end

  def handle_call({:ephemeral?, n}, _f, s), do: {:reply, Map.has_key?(s.ephemeral, n), s}

  # Jobs subscribes asynchronously, so it never blocks on us to start.
  @impl true
  def handle_cast({:subscribe, pid}, s) do
    targets =
      for {n, spec} <- Map.merge(s.agents, s.ephemeral), into: %{}, do: {n, target(s, n, spec)}

    # The previous scheduler may have died while its agent was busy, or
    # queued behind a notify turn. Never interrupt an unrelated request.
    for {_, {agent, ref}} <- s.requests do
      spawn(fn ->
        if GenAgent.Client.cancel_request(agent, ref) == {:error, :current},
          do: GenAgent.Client.interrupt_request(agent, ref)
      end)
    end

    send(pid, {:agent_snapshot, targets})
    {:noreply, %{s | listener: pid, requests: %{}}}
  end

  def handle_cast({:dispatched, owner, id, pid, ref}, %{listener: owner} = s) do
    {:noreply, put_in(s.requests[id], {pid, ref})}
  end

  def handle_cast({:settled, owner, id}, %{listener: owner} = s) do
    {:noreply, %{s | requests: Map.delete(s.requests, id)}}
  end

  def handle_cast({:task_agent_incarnations, tasks, open_agents}, s) do
    if Process.whereis(s.tasks) == tasks do
      verified =
        for {name, _} <- s.pending_task_agents,
            Map.get(open_agents, name) == s.incarnations[name],
            do: name

      s = Enum.reduce(verified, s, &restore_task_agent(&2, &1))
      if verified != [], do: save(s)

      unchecked =
        for {name, incarnation} <- s.incarnations,
            not is_map_key(open_agents, name) or is_map_key(s.pending_task_agents, name),
            into: %{},
            do: {name, incarnation}

      send(tasks, {:task_agent_incarnations, unchecked})
      {:noreply, s}
    else
      {:noreply, s}
    end
  end

  def handle_cast({:restore_task_agent, tasks, agent, incarnation}, s) do
    if Process.whereis(s.tasks) == tasks and s.incarnations[agent] == incarnation and
         is_map_key(s.pending_task_agents, agent) do
      s = restore_task_agent(s, agent)
      save(s)
      {:noreply, s}
    else
      {:noreply, s}
    end
  end

  def handle_cast({:retire_task_agent, agent, incarnation}, s) do
    retire_agent(s, agent, incarnation, nil)
  end

  # --------------------------------------------------------------- messages
  @impl true
  def handle_info({:session, n, backend, launch, sid}, s) do
    {:noreply, apply_session(s, n, backend, launch, sid, true)}
  end

  # The agent's turn failed because its stored session is gone: forget the id
  # now, so a restart does not try the dead one. Same launch and backend rules
  # as session reports; an id other than the one reported missing is newer and
  # stays.
  def handle_info({:session_missing, n, backend, launch, sid}, s),
    do: {:noreply, apply_session_missing(s, n, backend, launch, sid, true)}

  def handle_info(:persist_agent_retirements, %{store: _} = s) do
    s = %{s | retirement_save_pending: false}
    if save(s) == :ok, do: {:noreply, s}, else: {:noreply, queue_retirement_save(s)}
  end

  def handle_info(:persist_agent_retirements, s) do
    Writer.save(s.store_writer, snapshot(s), {self(), :retirement_retry})
    {:noreply, s}
  end

  def handle_info({:agent_store_saved, :retirement_retry, result}, s) do
    s = %{s | retirement_save_pending: false}
    if result == :ok, do: {:noreply, s}, else: {:noreply, queue_retirement_save(s)}
  end

  def handle_info({:agent_store_saved, {:session, n, tag}, _result}, s) do
    s =
      if s.session_writes[n] == tag,
        do: %{s | session_writes: Map.delete(s.session_writes, n)},
        else: s

    reads =
      Enum.flat_map(s.session_reads, fn {from, reply, tags} ->
        tags = MapSet.delete(tags, tag)

        if MapSet.size(tags) == 0 do
          GenServer.reply(from, reply)
          []
        else
          [{from, reply, tags}]
        end
      end)

    {:noreply, %{s | session_reads: reads}}
  end

  def handle_info({:agent_store_saved, :retirement_failed, _result}, s),
    do: {:noreply, queue_retirement_save(s)}

  def handle_info({:DOWN, mon, :process, _pid, reason}, s) do
    {n, monitors} = Map.pop(s.monitors, mon)

    s = %{
      s
      | monitors: monitors,
        pids: Map.delete(s.pids, n),
        active_backends: Map.delete(s.active_backends, n)
    }

    cond do
      n && known?(s, n) && abnormal?(reason) ->
        # Jobs hears only the outcome: the new pid, or pid nil if given up.
        {:noreply, s} = restart_crashed(n, reason, s)
        {:noreply, notify(s, n)}

      n ->
        {:noreply, notify(s, n)}

      true ->
        {:noreply, s}
    end
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ----------------------------------------------------------------- helpers
  # Options that a backend's schema marks `internal: true` are managed by the
  # runner or the backend and are not accepted from users. Definitions saved by
  # an earlier version can still carry one (for example Codex `verbose: false`),
  # which would now quarantine the agent. On load they are dropped with a
  # warning that names the owner and key.
  defp migrate_personas(s) do
    personas =
      Map.new(s.personas, fn {name, persona} ->
        persona =
          with true <- is_map(persona) and is_map(persona["options"]),
               {:ok, eff} <- Persona.effective(s.personas, name) do
            {backend, _} = Persona.resolve(s.base, eff, %{})
            options = drop_internal(s, "persona #{name}", backend, persona["options"])
            %{persona | "options" => options}
          else
            _ -> persona
          end

        {name, persona}
      end)

    %{s | personas: personas}
  end

  defp migrate_agent(s, name, %{"options" => options} = spec) when is_map(options) do
    {backend, _} = resolve(s, spec)
    %{spec | "options" => drop_internal(s, "agent #{name}", backend, options)}
  end

  defp migrate_agent(_s, _name, spec), do: spec

  defp drop_internal(s, owner, backend, options) do
    internal =
      case Map.fetch(s.backends, backend) do
        {:ok, spec} -> Backends.internal_keys(spec)
        :error -> []
      end

    Map.reject(options, fn {key, _value} ->
      drop? = to_string(key) in internal

      if drop? do
        Logger.warning(
          "gen_agent_server: dropped internal option #{GenAgentServer.PublicError.log_label(key)} " <>
            "from #{GenAgentServer.PublicError.log_label(owner)} (#{GenAgentServer.PublicError.log_label(backend)} manages it itself)"
        )
      end

      drop?
    end)
  end

  # Session reports carry the launch token of the process that sent them. Only
  # the current launch of an agent may change its stored session: a report from
  # a superseded launch (after a reset, update, stop or recreate) is dropped, as
  # is one issued by another backend.
  defp apply_session(s, n, backend, launch, sid, save?) do
    with true <- is_binary(launch) and s.launches[n] == launch,
         {:ok, %{"session_backend" => ^backend, "session_id" => old} = spec} when old != sid <-
           fetch_spec(s, n) do
      s = store_spec(s, n, %{spec | "session_id" => sid})
      if save?, do: save_session(s, n), else: s
    else
      _ -> s
    end
  end

  defp session_of(s, n) do
    case fetch_spec(s, n) do
      {:ok, spec} -> spec["session_id"]
      _ -> nil
    end
  end

  defp persist_session_change(s, n, before) do
    changed? = session_of(s, n) != before and Map.has_key?(s.agents, n)
    if changed?, do: {save_session(s, n), true}, else: {s, false}
  end

  defp apply_session_missing(s, n, backend, launch, sid, save?) do
    with true <- is_binary(launch) and s.launches[n] == launch,
         {:ok, %{"session_backend" => ^backend, "session_id" => stored} = spec}
         when is_binary(stored) <- fetch_spec(s, n),
         true <- is_binary(sid) and sid != "" and sid == stored do
      s = store_spec(s, n, %{spec | "session_id" => nil})
      if save?, do: save_session(s, n), else: s
    else
      _ -> s
    end
  end

  # Reports already in the mailbox from the agent's current launch, applied in
  # mailbox order (a session report and a later missing-session report for the
  # same id must not be reordered) before that launch is replaced, so its
  # latest session state is not lost. Later reports carry the old token and
  # are ignored.
  defp drain_sessions(s, n) do
    case s.launches[n] do
      nil ->
        s

      current ->
        receive do
          {:session, ^n, backend, ^current, sid} ->
            drain_sessions(apply_session(s, n, backend, current, sid, false), n)

          {:session_missing, ^n, backend, ^current, sid} ->
            drain_sessions(apply_session_missing(s, n, backend, current, sid, false), n)
        after
          0 -> s
        end
    end
  end

  # After `halt/2` has stopped the old agent (so nothing more can be produced),
  # reports it sent that were not yet in the mailbox at the first drain.
  defp final_drain(s, _n, nil), do: s

  defp final_drain(s, n, old_launch) do
    held = s.launches
    s = drain_sessions(%{s | launches: Map.put(held, n, old_launch)}, n)
    %{s | launches: held}
  end

  defp apply_changes(spec, changes, incoming) do
    opts =
      if changes["replace_options"],
        do: incoming,
        else: Map.merge(spec["options"], incoming)

    %{
      spec
      | "persona" => Map.get(changes, "persona", spec["persona"]),
        "backend" => Map.get(changes, "backend", spec["backend"]),
        "options" => opts
    }
    |> Map.put("runner_access", Map.get(changes, "runner_access", spec["runner_access"]) == true)
    |> with_labels(spec, changes)
  end

  defp with_labels(new, spec, %{"labels" => changes}) when not is_nil(changes) do
    case Labels.merge(spec["labels"], changes) do
      {:ok, labels} -> {:ok, Map.put(new, "labels", labels)}
      e -> e
    end
  end

  # Stored labels are checked too, so a definition quarantined for its labels
  # cannot be reactivated without fixing them.
  defp with_labels(new, _spec, _changes) do
    with :ok <- valid_labels(new), do: {:ok, new}
  end

  defp valid_labels(%{"labels" => labels}), do: Labels.validate(labels)
  defp valid_labels(_spec), do: :ok

  defp restart_crashed(n, reason, s) do
    s = drain_sessions(s, n)
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(Map.get(s.restarts, n, []), &(now - &1 < @restart_window_ms))

    if length(recent) >= @max_restarts do
      Logger.error(
        "gen_agent_server: #{n} crashed #{@max_restarts} times in #{@restart_window_ms}ms; giving up (#{GenAgentServer.PublicError.describe(reason)})"
      )

      {:noreply, %{s | crashed: MapSet.put(s.crashed, n)}}
    else
      Logger.warning(
        "gen_agent_server: #{n} crashed (#{GenAgentServer.PublicError.describe(reason)}); restarting with its session"
      )

      {:ok, spec} = fetch_spec(s, n)
      s = %{s | restarts: Map.put(s.restarts, n, [now | recent])}

      case launch(n, spec, s) do
        {:ok, s, spec} ->
          s = store_spec(s, n, spec)
          {:noreply, save_session(s, n)}

        {:error, _} ->
          {:noreply, %{s | crashed: MapSet.put(s.crashed, n)}}
      end
    end
  end

  # Ephemeral (run) agents have their own, larger limit: they are cheap
  # processes, and turn concurrency is bounded by the jobs queue instead.
  defp capacity(s, true = _ephemeral?) do
    if map_size(s.ephemeral) >= s.max_ephemeral,
      do: {:error, {:max_ephemeral, s.max_ephemeral}},
      else: :ok
  end

  defp capacity(s, false) do
    if map_size(s.agents) + map_size(s.pending_task_agents) >= s.max_agents,
      do: {:error, {:max_agents, s.max_agents}},
      else: :ok
  end

  defp abnormal?(reason),
    do: reason not in [:normal, :shutdown] and not match?({:shutdown, _}, reason)

  # For describing agents: a broken chain (possible only from seeds) falls back
  # to the persona's own definition; launching it reports the error.
  defp resolve(s, spec) do
    persona =
      case Persona.effective(s.personas, spec["persona"]) do
        {:ok, persona} -> persona
        {:error, _} -> s.personas[spec["persona"]]
      end

    Persona.resolve(s.base, persona, spec)
  end

  # Checked before an update halts the running agent (no generation: the hook
  # wiring is checked, not produced). A launch passes its generation, which
  # goes into the hook command.
  defp resolve_opts(s, spec, n, generation \\ nil) do
    target = if generation, do: {n, generation}

    with {:ok, persona} <- Persona.effective(s.personas, spec["persona"]),
         {:ok, {_, _, _, _, hooks?}} = ok <- validate(s, persona, spec, target),
         :ok <- hooks_access(hooks?, spec),
         do: ok
  end

  # Server options are split off before the backend sees the rest:
  # `watchdog_ms` configures the GenAgent process, `hooks` makes the server
  # add provider hook settings (see GenAgentServer.Hooks).
  @runner_keys ["watchdog_ms", "hooks"]

  # `target` is `{name, generation}` of the launch; nil when only validating,
  # which checks the hook wiring without producing it.
  defp validate(s, persona, agent, target \\ nil) do
    {backend, options} = Persona.resolve(s.base, persona, agent)
    {runner, options} = Map.split(options, @runner_keys)
    {hooks, runner} = Map.pop(runner, "hooks")

    case Map.fetch(s.backends, backend) do
      {:ok, spec} ->
        with {:ok, runner} <- runner_opts(runner),
             {:ok, hooks?} <- hooks_flag(hooks),
             {:ok, options} <- with_hooks(s, hooks?, spec, backend, options, target),
             {:ok, opts} <- Backends.validate(spec, options, s.scrub_env),
             do: {:ok, {backend, spec.module, opts, runner, hooks?}}

      :error ->
        {:error, {:unknown_backend, backend, Map.keys(s.backends)}}
    end
  end

  defp hooks_flag(v) when is_boolean(v), do: {:ok, v}
  defp hooks_flag(nil), do: {:ok, false}
  defp hooks_flag(v), do: {:error, {:invalid_option, "hooks", v}}

  defp with_hooks(_s, false, _spec, _backend, options, _target), do: {:ok, options}

  defp with_hooks(s, true, spec, backend, options, target),
    do: GenAgentServer.Hooks.wire(spec, backend, options, s.hooks, target)

  # The hook calls back with the runner token, so it can reach only agents
  # runners may reach.
  defp hooks_access(true, spec) do
    if runner_access?(spec), do: :ok, else: {:error, :hooks_require_runner_access}
  end

  defp hooks_access(false, _spec), do: :ok

  # Each launch registers its generation and pid; Hooks monitors the pid, so
  # a stopped or crashed agent refuses messages and its callbacks.
  defp register_hooks(%{hooks_server: nil}, _n, _hooks?, _spec, _gen, _pid), do: :ok

  defp register_hooks(s, n, true, spec, generation, pid),
    do: GenAgentServer.Hooks.launched(s.hooks_server, n, generation, pid, runner_access?(spec))

  defp register_hooks(s, n, false, _spec, _gen, _pid), do: disable_hooks(s, n)

  defp disable_hooks(%{hooks_server: nil}, _n), do: :ok
  defp disable_hooks(s, n), do: GenAgentServer.Hooks.disable(s.hooks_server, n)

  defp hooks_counters(%{hooks_server: nil}, _n), do: nil
  defp hooks_counters(s, n), do: GenAgentServer.Hooks.counters(s.hooks_server, n)

  defp runner_opts(runner) do
    Enum.reduce_while(runner, {:ok, []}, fn
      {"watchdog_ms", v}, {:ok, acc} when is_integer(v) and v > 0 ->
        {:cont, {:ok, [{:watchdog_ms, v} | acc]}}

      {"watchdog_ms", "infinity"}, {:ok, acc} ->
        {:cont, {:ok, [{:watchdog_ms, :infinity} | acc]}}

      {k, v}, _ ->
        {:halt, {:error, {:invalid_option, k, v}}}
    end)
  end

  # Re-parenting `n` also lengthens the chains of everything that extends it.
  defp descendants_within_depth(personas, n) do
    Enum.find_value(Map.keys(personas), :ok, fn name ->
      case Persona.chain(personas, name) do
        {:error, {:persona_chain_too_deep, chain}} = error -> if n in chain, do: error
        _ -> nil
      end
    end)
  end

  defp valid_extends(%{"extends" => parent}) when not is_binary(parent),
    do: {:error, {:invalid_extends, parent}}

  defp valid_extends(_persona), do: :ok

  # A change to `n` must leave everything that extends it valid. Nearest first.
  defp valid_descendants(s, personas, n) do
    descendants =
      for name <- Map.keys(personas),
          name != n,
          {:ok, chain} <- [Persona.chain(personas, name)],
          n in chain,
          do: {length(chain), name}

    Enum.reduce_while(Enum.sort(descendants), :ok, fn {_depth, name}, :ok ->
      {:ok, merged} = Persona.effective(personas, name)

      case validate(s, merged, %{}) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:invalid_descendant, name, reason}}}
      end
    end)
  end

  # A session id only means something to the backend that issued it. State saved
  # without "session_backend" is taken to belong to the backend launching now.
  defp bind_session(spec, backend) do
    session_id = if spec["session_backend"] in [nil, backend], do: spec["session_id"]
    Map.merge(spec, %{"session_id" => session_id, "session_backend" => backend})
  end

  defp target(s, n, spec) do
    %{
      pid: s.pids[n],
      # The backend the running agent was launched with, else the one it would get.
      backend: Map.get(s.active_backends, n) || elem(resolve(s, spec), 0),
      persona: spec["persona"],
      ephemeral: Map.has_key?(s.ephemeral, n),
      incarnation: s.incarnations[n],
      revision: Map.get(s.revisions, n, 0),
      runner_access: runner_access?(spec),
      labels: Labels.of(spec),
      principal: spec["principal"],
      run: spec["run"] == true,
      task: spec["task"] == true,
      seq: s.seq
    }
  end

  defp notify(s, n) do
    publish_incarnation(s, n)
    notify_jobs(s, n)
  end

  defp publish_incarnation(s, n) do
    case Map.fetch(s.incarnations, n) do
      {:ok, incarnation} -> :ets.insert(s.incarnation_table, {n, incarnation})
      :error -> :ets.delete(s.incarnation_table, n)
    end
  end

  defp notify_jobs(%{listener: nil} = s, _n), do: s

  # A pushed target with pid nil means the agent is not running and no
  # restart is under way (stopped, crashed past its limit, failed to launch).
  defp notify_jobs(s, n) do
    s = %{s | seq: s.seq + 1}

    msg =
      case fetch_spec(s, n) do
        {:ok, spec} -> {:agent_target, n, target(s, n, spec)}
        _ -> {:agent_removed, n, s.seq}
      end

    send(s.listener, msg)
    s
  end

  defp relaunch(n, spec, s) do
    case launch(n, spec, s) do
      {:ok, s, spec} ->
        s = store_spec(s, n, spec)
        save_session(s, n)

      {:error, _} ->
        %{s | crashed: MapSet.put(s.crashed, n)}
    end
  end

  # Starts the agent, resuming `sid` when there is one. Returns the session id
  # the agent actually started with: `nil` after a fallback to a fresh session.
  #
  # Only a session that is known to be unusable falls back to a fresh start: a
  # backend without resume support, or a classified missing session (see
  # `Backends.resume_target_missing?/1`). Any other startup failure (options,
  # credentials, executable) is returned as is, not masked by a fresh start.
  # The bundled CLI adapters accept any id at startup and only discover a
  # missing session on the first prompt; that failure surfaces as a job error
  # (the stored id is then cleared, see `{:session_missing, ...}`).
  defp start_resumed(s, _n, agent_opts, nil),
    do: with({:ok, pid} <- start_agent_process(s, agent_opts), do: {:ok, pid, nil})

  defp start_resumed(s, n, agent_opts, sid) do
    case start_agent_process(s, [{:resume, sid} | agent_opts]) do
      {:ok, pid} ->
        {:ok, pid, sid}

      {:error, {:backend_start_failed, reason}} = error ->
        if resume_fallback?(reason, sid) do
          Logger.warning(
            "gen_agent_server: could not resume session #{GenAgentServer.PublicError.log_label(sid)} " <>
              "for #{GenAgentServer.PublicError.log_label(n)} " <>
              "(#{GenAgentServer.PublicError.describe(reason)}); starting a fresh session"
          )

          with {:ok, pid} <- start_agent_process(s, agent_opts),
               do: {:ok, pid, nil}
        else
          error
        end

      other ->
        other
    end
  end

  defp start_agent_process(%{agent_supervisor: nil}, agent_opts),
    do: GenAgent.start_agent(GenAgentServer.Agent, agent_opts)

  defp start_agent_process(s, agent_opts) do
    spec =
      GenAgent.child_spec(GenAgentServer.Agent, [
        {:task_supervisor, s.agent_task_supervisor} | agent_opts
      ])

    DynamicSupervisor.start_child(s.agent_supervisor, spec)
  end

  defp stop_previous_agents(%{agent_supervisor: nil}), do: :ok

  # All at once with one deadline, as a supervisor shutdown would, rather
  # than one terminate_child after another: each agent may take up to its
  # shutdown timeout. An exit signal from a process other than the parent
  # does not stop a trapping agent, so each gets a `:sys.terminate/3` (which
  # runs its cleanup) from a helper process; the supervisor drops each
  # temporary child as it exits. Agents still running at the deadline are
  # killed.
  defp stop_previous_agents(%{agent_supervisor: sup}) do
    pids = for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), is_pid(pid), do: pid
    mons = Map.new(pids, &{Process.monitor(&1), &1})

    Enum.each(pids, fn pid ->
      spawn(fn ->
        try do
          :sys.terminate(pid, :shutdown, :infinity)
        catch
          :exit, _ -> :ok
        end
      end)
    end)

    deadline = System.monotonic_time(:millisecond) + @previous_agents_shutdown_ms
    await_down(mons, deadline)
  end

  defp await_down(mons, _deadline) when map_size(mons) == 0, do: :ok

  defp await_down(mons, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, mon, :process, _pid, _} when is_map_key(mons, mon) ->
        await_down(Map.delete(mons, mon), deadline)
    after
      left ->
        Enum.each(mons, fn {_, pid} -> Process.exit(pid, :kill) end)
        for {mon, _} <- mons, do: receive(do: ({:DOWN, ^mon, _, _, _} -> :ok))
        :ok
    end
  end

  defp resume_fallback?({:resume_unsupported, _backend}, _sid), do: true
  defp resume_fallback?(reason, sid), do: Backends.resume_target_missing?(reason, sid)

  # Core accepts only nil or a non-empty binary as :resume.
  defp clean_session(%{"session_id" => sid} = spec, _n) when is_binary(sid) and sid != "",
    do: spec

  defp clean_session(%{"session_id" => nil} = spec, _n), do: spec

  defp clean_session(spec, n) do
    Logger.warning(
      "gen_agent_server: ignoring invalid stored session id for #{GenAgentServer.PublicError.log_label(n)}; starting a fresh session"
    )

    %{spec | "session_id" => nil}
  end

  # Returns the spec as launched, which the caller must store and save: its
  # session id is cleared when the stored one was invalid or unusable.
  defp launch(n, spec, s) do
    # Unique per launch: session reports from a superseded launch are ignored,
    # and so are hook callbacks (it is the hook command's generation).
    launch_ref = random_id(8)

    with {:ok, {backend, mod, opts, runner, hooks?}} <- resolve_opts(s, spec, n, launch_ref) do
      spec = spec |> bind_session(backend) |> clean_session(n)

      agent_opts =
        runner ++
          [
            name: n,
            backend: mod,
            backend_opts: opts,
            backend_name: backend,
            agent_name: n,
            manager: self(),
            launch: launch_ref
          ]

      case start_resumed(s, n, agent_opts, spec["session_id"]) do
        {:ok, pid, started_with} ->
          mon = Process.monitor(pid)
          register_hooks(s, n, hooks?, spec, launch_ref, pid)
          register_live(s, n, Backends.live?(s.backends[backend], opts), spec, pid)

          {:ok,
           %{
             s
             | pids: Map.put(s.pids, n, pid),
               active_backends: Map.put(s.active_backends, n, backend),
               launches: Map.put(s.launches, n, launch_ref),
               monitors: Map.put(s.monitors, mon, n),
               crashed: MapSet.delete(s.crashed, n)
           }, %{spec | "session_id" => started_with}}

        # Runner callers must not mistake what a backend returned for an error
        # the server produced: keep its origin. Admins get the bare reason.
        {:error, {:backend_start_failed, r}} ->
          if Backends.tagging?(), do: {:error, {:backend_error, r}}, else: {:error, r}

        {:error, r} ->
          {:error, r}
      end
    end
  end

  defp halt(n, s) do
    case Map.pop(s.pids, n) do
      {nil, _} ->
        %{s | launches: Map.delete(s.launches, n)}

      {pid, pids} ->
        {mon, _} = Enum.find(s.monitors, {nil, nil}, fn {_m, name} -> name == n end)
        if mon, do: Process.demonitor(mon, [:flush])
        GenAgent.stop(n, s.agent_supervisor || GenAgent.AgentSupervisor)
        wait_unregistered(n, pid)

        %{
          s
          | pids: pids,
            active_backends: Map.delete(s.active_backends, n),
            launches: Map.delete(s.launches, n),
            monitors: Map.delete(s.monitors, mon)
        }
    end
  end

  # Registry entries are removed asynchronously after the process exits.
  defp wait_unregistered(n, pid, tries \\ 100) do
    if tries > 0 and (Process.alive?(pid) or GenAgent.whereis(n)),
      do:
        (
          Process.sleep(10)
          wait_unregistered(n, pid, tries - 1)
        ),
      else: :ok
  end

  defp idle_or_forced(s, n, force) do
    with pid when is_pid(pid) <- s.pids[n],
         %{state: :processing} when force != true <- :gen_statem.call(pid, :status) do
      {:error, :busy}
    else
      _ -> :ok
    end
  end

  # A runner run must name an existing persona, may not override the backend,
  # and may set only options the persona's backend describes and does not
  # mark sensitive, internal or secret (and never env).
  defp scope_policy(nil, _attrs), do: :ok

  defp scope_policy(scope, attrs) do
    if Scope.persona?(scope, attrs["persona"]),
      do: :ok,
      else: {:error, {:unknown_persona, attrs["persona"]}}
  end

  defp runner_policy(s, attrs) do
    persona = attrs["persona"]
    overrides = attrs["options"] || %{}

    cond do
      not is_binary(persona) ->
        {:error, :runner_persona_required}

      not is_nil(attrs["backend"]) ->
        {:error, :runner_backend_override}

      true ->
        with {:ok, effective} <- Persona.effective(s.personas, persona),
             {backend, _} = Persona.resolve(s.base, effective, %{}),
             {:ok, spec} <- fetch_backend(s, backend) do
          Backends.check_runner_overrides(spec, overrides)
        end
    end
  end

  defp fetch_backend(s, backend) do
    case Map.fetch(s.backends, backend) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, {:unknown_backend, backend, Map.keys(s.backends)}}
    end
  end

  defp describe_persona(s, name, %{"options" => options} = persona, role) do
    names =
      case Persona.chain(s.personas, name) do
        {:ok, names} -> Enum.reverse(names)
        {:error, _} -> [name]
      end

    backend = Enum.find_value(names, &s.personas[&1]["backend"]) || s.base["backend"] || "claude"
    %{persona | "options" => Backends.redact_options(s.backends[backend], options, role)}
  end

  defp describe_persona(_s, _name, persona, _role), do: persona

  defp describe(s, n, spec, role \\ :admin) do
    {backend, options} = resolve(s, spec)
    # Classify options with the schema of the backend the agent runs, not the
    # one its persona resolves to now.
    # A key is hidden if either schema hides it: options accepted under the
    # running backend, and options inherited from the persona's current one.
    schema_spec =
      Enum.uniq([s.backends[Map.get(s.active_backends, n)], s.backends[backend]])

    description =
      Map.merge(summary(s, n, spec), %{
        "options" => Backends.redact_options(schema_spec, spec["options"], role),
        "backend" => backend,
        "effective_options" => Backends.redact_options(schema_spec, options, role),
        "session_id" => spec["session_id"]
      })

    # Content-free hook counters, for agents launched with hooks enabled.
    counters = hooks_counters(s, n)
    description = Map.put(description, "delivery", delivery(s, n, counters))
    if counters, do: Map.put(description, "hooks", counters), else: description
  end

  # How `GenAgentServer.message/3` can reach this agent, as it was launched.
  defp delivery(s, n, counters) do
    cond do
      is_nil(s.pids[n]) -> "none"
      live?(s, n) -> "live"
      counters -> "hook"
      true -> "none"
    end
  end

  defp live?(%{hooks_server: nil}, _n), do: false
  defp live?(s, n), do: GenAgentServer.Hooks.live?(s.hooks_server, n, :admin)

  # After register_hooks/6, which drops both entries of an agent without hooks.
  defp register_live(%{hooks_server: nil}, _n, _live?, _spec, _pid), do: :ok

  defp register_live(s, n, live?, spec, pid) do
    pid = if live?, do: pid
    GenAgentServer.Hooks.live_launched(s.hooks_server, n, pid, runner_access?(spec))
  end

  defp summary(s, n, spec) do
    {backend, options} = resolve(s, spec)
    pid = s.pids[n]
    status = pid && safe_status(pid)

    working_dir =
      case status do
        %{agent_state: %{working_dir: path}} -> path
        nil when is_nil(pid) -> Map.get(options, "working_dir", options["cwd"])
        _ -> nil
      end

    %{
      "name" => n,
      "persona" => spec["persona"],
      "backend" => backend,
      "ephemeral" => Map.has_key?(s.ephemeral, n),
      "state" =>
        cond do
          is_map(status) -> to_string(status.state)
          MapSet.member?(s.crashed, n) -> "crashed"
          true -> "stopped"
        end,
      "queued" => (is_map(status) && status.queued) || 0,
      "turns" => (is_map(status) && status.agent_state[:turns]) || 0,
      "cwd_exists" => GenAgentServer.Agent.cwd_exists(working_dir),
      "runner_access" => runner_access?(spec),
      "labels" => Labels.of(spec),
      "has_session" => is_binary(spec["session_id"])
    }
  end

  defp safe_status(pid) do
    :gen_statem.call(pid, :status, 2_000)
  catch
    :exit, _ -> nil
  end

  defp store_spec(s, n, spec) do
    if Map.has_key?(s.ephemeral, n),
      do: put_in(s.ephemeral[n], spec),
      else: put_in(s.agents[n], spec)
  end

  defp fetch_spec(s, n) do
    case s.agents[n] || s.ephemeral[n] do
      nil -> {:error, {:unknown_agent, n}}
      spec -> {:ok, spec}
    end
  end

  defp known?(s, n),
    do:
      Map.has_key?(s.agents, n) or Map.has_key?(s.ephemeral, n) or Map.has_key?(s.quarantined, n) or
        Map.has_key?(s.pending_task_agents, n)

  defp agents_using(s, p) do
    for {a, spec} <- Enum.concat([s.agents, s.ephemeral, s.pending_task_agents]),
        spec["persona"] == p,
        do: a
  end

  defp restore_task_agent(s, name) do
    {attrs, pending} = Map.pop!(s.pending_task_agents, name)
    s = %{s | pending_task_agents: pending} |> boot_agent(name, attrs) |> notify(name)
    :ets.delete(s.incarnation_table, {:pending_task_agent, name})
    s
  end

  defp personas_extending(s, p),
    do: Enum.sort(for({n, persona} <- s.personas, persona["extends"] == p, do: n))

  # Runners get a stable status only: the reason can carry backend text.
  defp invalid_summary(name, entry, :runner),
    do: %{
      "name" => name,
      "state" => "invalid",
      "status" => "invalid",
      "labels" => Labels.of(entry.definition)
    }

  defp invalid_summary(name, entry, _role),
    do: %{
      "name" => name,
      "state" => "invalid",
      "status" => "invalid",
      "reason" => entry.reason,
      "labels" => Labels.of(entry.definition)
    }

  defp base_role({:scoped, _}), do: :runner
  defp base_role(role), do: role

  defp runner_access?(%{"runner_access" => true}), do: true
  defp runner_access?(_), do: false

  defp valid_flag(attrs) do
    case Map.fetch(attrs, "runner_access") do
      {:ok, v} when not is_boolean(v) ->
        {:error, {:invalid_option, "runner_access", :not_a_boolean}}

      _ ->
        :ok
    end
  end

  defp normalize_spec(name, attrs) when is_map(attrs) do
    defaults = %{"persona" => nil, "backend" => nil, "options" => %{}, "session_id" => nil}
    spec = Map.merge(defaults, attrs)
    spec = if is_nil(spec["options"]), do: %{spec | "options" => %{}}, else: spec

    with :ok <- valid_name(name),
         :ok <- object(spec["options"]),
         do: {:ok, spec}
  end

  defp normalize_spec(_name, _attrs), do: {:error, :agent_spec_must_be_an_object}

  defp valid_name(n),
    do:
      if(is_binary(n) and Regex.match?(@name_re, n), do: :ok, else: {:error, {:invalid_name, n}})

  # A new agent has no stored value a "[redacted]" placeholder could restore
  # (and it would mask an inherited one), so it is an invalid option, before
  # anything is launched or saved.
  defp no_placeholders(options) when is_map(options) do
    case Enum.find(options, fn {_k, v} -> v == "[redacted]" end) do
      nil ->
        :ok

      {key, _} ->
        error = {:invalid_option, to_string(key), :unresolved_placeholder}
        {:error, if(Backends.tagging?(), do: {:server_error, error}, else: error)}
    end
  end

  defp no_placeholders(_options), do: :ok

  defp restore_redacted(incoming, stored) do
    Enum.reduce_while(incoming, {:ok, incoming}, fn
      {key, "[redacted]"}, {:ok, options} ->
        case Map.fetch(stored || %{}, key) do
          {:ok, value} -> {:cont, {:ok, Map.put(options, key, value)}}
          :error -> {:halt, {:error, {:redacted_option_without_value, key}}}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  defp object(m) when is_map(m), do: :ok
  defp object(_), do: {:error, :options_must_be_an_object}
  defp random_id(bytes), do: :crypto.strong_rand_bytes(bytes) |> Base.encode16(case: :lower)

  # The incarnation check also guards recovery against stopping a replacement.
  defp retire_agent(s, n, inc, from) do
    if s.incarnations[n] == inc,
      do: stop_agent(s, n, from, :retirement),
      else: reply_now(s, from, {:error, {:unknown_agent, n}})
  end

  defp stop_agent(s, n, from, kind) when is_map_key(s.quarantined, n) do
    :ets.delete(s.incarnation_table, n)

    deleted_seeds =
      if MapSet.member?(s.seed_names, n),
        do: Enum.uniq([n | s.deleted_seeds]),
        else: s.deleted_seeds

    s = %{
      s
      | quarantined: Map.delete(s.quarantined, n),
        incarnations: Map.delete(s.incarnations, n),
        deleted_seeds: deleted_seeds
    }

    reply_after_save(s, from, :ok, kind)
  end

  defp stop_agent(s, n, from, kind) do
    if known?(s, n) do
      persistent? = Map.has_key?(s.agents, n) or Map.has_key?(s.pending_task_agents, n)
      :ets.delete(s.incarnation_table, n)
      :ets.delete(s.incarnation_table, {:pending_task_agent, n})
      s = halt(n, s)
      disable_hooks(s, n)

      s = %{
        s
        | agents: Map.delete(s.agents, n),
          pending_task_agents: Map.delete(s.pending_task_agents, n),
          ephemeral: Map.delete(s.ephemeral, n),
          crashed: MapSet.delete(s.crashed, n),
          restarts: Map.delete(s.restarts, n),
          incarnations: Map.delete(s.incarnations, n)
      }

      s = notify(s, n)
      if persistent?, do: reply_after_save(s, from, :ok, kind), else: reply_now(s, from, :ok)
    else
      reply_now(s, from, {:error, {:unknown_agent, n}})
    end
  end

  defp reply_after_save_if_kept(s, n, from, reply) do
    if Map.has_key?(s.agents, n),
      do: reply_after_save(s, from, reply),
      else: reply_now(s, from, reply)
  end

  defp reply_after_replacement(s, n, from, reply, previous_session) do
    if s.store_writer != nil and is_map_key(s.agents, n) and session_of(s, n) != previous_session do
      {:noreply, save_session(s, n, from, reply)}
    else
      reply_after_save_if_kept(s, n, from, reply)
    end
  end

  defp reply_now(s, nil, _reply), do: {:noreply, s}
  defp reply_now(s, _from, reply), do: {:reply, reply, s}

  defp reply_after_save(s, from, reply, kind \\ :regular)

  defp reply_after_save(%{store: _} = s, from, reply, kind) do
    result = save(s)
    s = if kind == :retirement and result != :ok, do: queue_retirement_save(s), else: s
    reply_now(s, from, Writer.persistence_reply(result, reply))
  end

  defp reply_after_save(%{store_writer: nil} = s, from, reply, _kind),
    do: reply_now(s, from, reply)

  defp reply_after_save(s, from, reply, kind) do
    Writer.save(s.store_writer, snapshot(s), {self(), {:reply, from, reply, kind}})
    {:noreply, s}
  end

  # A failed update can still have queued a confirmed session change.
  defp reply_after_writes(%{store_writer: writer} = s, from, reply, true)
       when not is_nil(writer) do
    Writer.reply_after_saves(writer, {self(), {:reply, from, reply, :regular}})
    {:noreply, s}
  end

  defp reply_after_writes(s, from, reply, _pending), do: reply_now(s, from, reply)

  defp reply_after_sessions(s, from, reply, names) do
    tags = s.session_writes |> Map.take(names) |> Map.values() |> MapSet.new()

    if MapSet.size(tags) == 0,
      do: {:reply, reply, s},
      else: {:noreply, %{s | session_reads: [{from, reply, tags} | s.session_reads]}}
  end

  defp queue_retirement_save(%{retirement_save_pending: true} = s), do: s

  defp queue_retirement_save(s) do
    Process.send_after(self(), :persist_agent_retirements, @retirement_retry_ms)
    %{s | retirement_save_pending: true}
  end

  defp save(%{store: store} = s), do: Writer.persist(store, snapshot(s))
  defp save(%{store_writer: nil}), do: :ok
  defp save(s), do: Writer.save(s.store_writer, snapshot(s))

  defp save_session(%{store: _} = s, n) do
    if is_map_key(s.agents, n), do: save(s)
    s
  end

  defp save_session(s, n) do
    if s.store_writer && is_map_key(s.agents, n) do
      save_session(s, n, nil, :ok)
    else
      s
    end
  end

  defp save_session(s, n, from, reply) do
    tag = make_ref()
    Writer.save(s.store_writer, snapshot(s), {self(), {:session_reply, n, tag, from, reply}})
    put_in(s.session_writes[n], tag)
  end

  defp snapshot(s) do
    agents =
      Enum.reduce(s.quarantined, Map.merge(s.agents, s.pending_task_agents), fn {name, entry},
                                                                                acc ->
        Map.put(acc, name, entry.definition)
      end)

    state = %{"personas" => s.personas, "agents" => agents}

    # A restored definition keeps its runner monitor grant. Removing and
    # recreating the name still generates a new identity.
    state =
      if s.retain_incarnations do
        Map.put(state, "agent_incarnations", Map.take(s.incarnations, Map.keys(agents)))
      else
        state
      end

    if s.deleted_seeds == [],
      do: state,
      else: Map.put(state, "deleted_agent_seeds", s.deleted_seeds)
  end
end
