defmodule GenAgentServer.Manager do
  @moduledoc false
  # Owns personas and agents. Persists both through the configured store,
  # starts agents with their backend session resumed, monitors them, and
  # restarts crashed agents (GenAgent's own children are :temporary).
  use GenServer
  require Logger

  alias GenAgentServer.{Backends, Persona}

  @name_re ~r/^[a-z][a-z0-9_-]{0,47}$/
  @restart_window_ms 60_000
  @max_restarts 3

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  @impl true
  def init(opts) do
    {store_mod, store_opts} = Keyword.get(opts, :store, {GenAgentServer.Store.Memory, []})
    {:ok, store} = store_mod.init(store_opts)
    {:ok, saved} = store_mod.load(store)

    seeds = Keyword.get(opts, :agents, %{})
    deleted_seeds = saved["deleted_agent_seeds"] || []
    definitions = Map.merge(Map.drop(seeds, deleted_seeds), saved["agents"] || %{})

    state = %{
      store: {store_mod, store},
      backends: Backends.registry(Keyword.get(opts, :backends, %{})),
      base: Keyword.get(opts, :base, %{}),
      max_agents: Keyword.get(opts, :max_agents, 32),
      max_ephemeral: Keyword.get(opts, :max_ephemeral, 256),
      personas: Map.merge(Keyword.get(opts, :personas, %{}), saved["personas"] || %{}),
      agents: %{},
      quarantined: %{},
      seed_names: MapSet.new(Map.keys(seeds)),
      deleted_seeds: deleted_seeds,
      ephemeral: %{},
      pids: %{},
      active_backends: %{},
      monitors: %{},
      restarts: %{},
      crashed: MapSet.new(),
      # A fresh id per agent definition: kept across crash restarts and
      # updates, new when a name is stopped and created again.
      incarnations: %{},
      # The Jobs process, which gets {:agent_target, ...} pushes, and a counter
      # that orders them against lookups.
      listener: nil,
      seq: 0
    }

    {:ok, state, {:continue, {:boot, definitions}}}
  end

  @impl true
  def handle_continue({:boot, definitions}, s) do
    s =
      Enum.reduce(definitions, s, fn {name, attrs}, acc ->
        with {:ok, spec} <- normalize_spec(name, attrs),
             {:ok, running, spec} <-
               launch(name, spec, put_in(acc.incarnations[name], random_id(6))) do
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

            put_in(acc.quarantined[name], %{definition: attrs, reason: reason})
        end
      end)

    save(s)
    {:noreply, s}
  end

  # ---------------------------------------------------------------- personas
  @impl true
  def handle_call(:backends, _f, s), do: {:reply, Map.keys(s.backends), s}

  def handle_call({:backend_spec, name}, _f, s), do: {:reply, Map.fetch(s.backends, name), s}

  def handle_call(:persona_list, _f, s) do
    personas =
      Map.new(s.personas, fn {name, persona} -> {name, describe_persona(s, name, persona)} end)

    {:reply, personas, s}
  end

  def handle_call({:persona_get, n}, _f, s) do
    case Map.fetch(s.personas, n) do
      {:ok, persona} -> {:reply, {:ok, describe_persona(s, n, persona)}, s}
      :error -> {:reply, {:error, {:unknown_persona, n}}, s}
    end
  end

  def handle_call({:persona_put, n, attrs}, _f, s) do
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
      reply = save(s, {:ok, %{"persona" => n, "agents_using" => agents_using(s, n)}})
      {:reply, reply, s}
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:persona_delete, n}, _f, s) do
    users = %{"agents" => agents_using(s, n), "personas" => personas_extending(s, n)}

    cond do
      not Map.has_key?(s.personas, n) ->
        {:reply, {:error, {:unknown_persona, n}}, s}

      users != %{"agents" => [], "personas" => []} ->
        {:reply, {:error, {:persona_in_use, users}}, s}

      true ->
        s = %{s | personas: Map.delete(s.personas, n)}
        {:reply, save(s, :ok), s}
    end
  end

  # ------------------------------------------------------------------ agents
  def handle_call({:agent_start, n, attrs}, _f, s) do
    ephemeral? = attrs["ephemeral"] == true
    n = if ephemeral? and is_nil(n), do: "run-" <> random_id(4), else: n

    with {:ok, spec} <- normalize_spec(n, Map.take(attrs, ["persona", "backend", "options"])),
         :ok <- if(known?(s, n), do: {:error, {:already_exists, n}}, else: :ok),
         :ok <- capacity(s, ephemeral?),
         {:ok, s, spec} <- launch(n, spec, put_in(s.incarnations[n], random_id(6))) do
      s = if ephemeral?, do: put_in(s.ephemeral[n], spec), else: put_in(s.agents[n], spec)
      reply = if ephemeral?, do: {:ok, n}, else: save(s, {:ok, n})
      {:reply, reply, notify(s, n)}
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:agent_update, n, changes}, _f, s) do
    with {:ok, spec} <- fetch_spec(s, n),
         :ok <- object(changes["options"] || %{}),
         {:ok, incoming} <- restore_redacted(changes["options"] || %{}, spec["options"]),
         :ok <- idle_or_forced(s, n, changes["force"]) do
      opts =
        if changes["replace_options"],
          do: incoming,
          else: Map.merge(spec["options"], incoming)

      new = %{
        spec
        | "persona" => Map.get(changes, "persona", spec["persona"]),
          "backend" => Map.get(changes, "backend", spec["backend"]),
          "options" => opts
      }

      # `launch` drops a session issued by another backend. An agent that has not
      # launched since backends were recorded gets its current one as the issuer.
      {old_backend, _} = resolve(s, spec)
      new = Map.put_new(new, "session_backend", old_backend)
      new = if changes["reset_session"] == true, do: %{new | "session_id" => nil}, else: new

      with {:ok, _} <- resolve_opts(s, new),
           s <- halt(n, s),
           {:ok, s, new} <- launch(n, new, s) do
        s = store_spec(s, n, new)
        reply = {:ok, describe(s, n, new)}
        reply = if Map.has_key?(s.agents, n), do: save(s, reply), else: reply
        {:reply, reply, notify(s, n)}
      else
        {:error, _} = e ->
          # Keep the agent running on its old definition if the new one failed.
          s = if Map.has_key?(s.pids, n), do: s, else: relaunch(n, spec, s)
          {:reply, e, notify(s, n)}
      end
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:agent_stop, n}, _f, s) when is_map_key(s.quarantined, n) do
    deleted_seeds =
      if MapSet.member?(s.seed_names, n),
        do: Enum.uniq([n | s.deleted_seeds]),
        else: s.deleted_seeds

    s = %{s | quarantined: Map.delete(s.quarantined, n), deleted_seeds: deleted_seeds}
    {:reply, save(s, :ok), s}
  end

  def handle_call({:agent_stop, n}, _f, s) do
    if known?(s, n) do
      persistent? = Map.has_key?(s.agents, n)
      s = halt(n, s)

      s = %{
        s
        | agents: Map.delete(s.agents, n),
          ephemeral: Map.delete(s.ephemeral, n),
          crashed: MapSet.delete(s.crashed, n),
          restarts: Map.delete(s.restarts, n),
          incarnations: Map.delete(s.incarnations, n)
      }

      reply = if persistent?, do: save(s, :ok), else: :ok
      {:reply, reply, notify(s, n)}
    else
      {:reply, {:error, {:unknown_agent, n}}, s}
    end
  end

  def handle_call({:agent_get, n}, _f, s) when is_map_key(s.quarantined, n),
    do: {:reply, {:ok, invalid_summary(n, s.quarantined[n])}, s}

  def handle_call({:agent_get, n}, _f, s) do
    case fetch_spec(s, n) do
      {:ok, spec} -> {:reply, {:ok, describe(s, n, spec)}, s}
      e -> {:reply, e, s}
    end
  end

  def handle_call(:agent_list, _f, s) do
    all = Map.merge(s.agents, s.ephemeral)
    active = Enum.map(all, fn {n, spec} -> summary(s, n, spec) end)
    invalid = Enum.map(s.quarantined, fn {n, entry} -> invalid_summary(n, entry) end)
    {:reply, Enum.sort_by(active ++ invalid, & &1["name"]), s}
  end

  def handle_call({:whereis, n}, _f, s), do: {:reply, Map.get(s.pids, n), s}

  # Jobs subscribes once and gets every known agent's target; after that the
  # manager pushes changes, so Jobs never blocks on the manager to dispatch.
  # A run agent, with the incarnation its creator must dispose of on failure.
  def handle_call({:agent_start_run, attrs}, f, s) do
    case handle_call({:agent_start, nil, Map.put(attrs, "ephemeral", true)}, f, s) do
      {:reply, {:ok, n}, s} -> {:reply, {:ok, n, s.incarnations[n]}, s}
      other -> other
    end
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
      s = halt(n, s)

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

    send(pid, {:agent_snapshot, targets})
    {:noreply, %{s | listener: pid}}
  end

  # --------------------------------------------------------------- messages
  @impl true
  def handle_info({:session, n, backend, sid}, s) do
    # A report still queued from before a backend switch is ignored.
    case fetch_spec(s, n) do
      {:ok, %{"session_backend" => ^backend, "session_id" => old} = spec} when old != sid ->
        s = store_spec(s, n, %{spec | "session_id" => sid})
        save(s)
        {:noreply, s}

      _ ->
        {:noreply, s}
    end
  end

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
  defp restart_crashed(n, reason, s) do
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
          save(s)
          {:noreply, s}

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
    if map_size(s.agents) >= s.max_agents, do: {:error, {:max_agents, s.max_agents}}, else: :ok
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

  defp resolve_opts(s, spec) do
    with {:ok, persona} <- Persona.effective(s.personas, spec["persona"]),
         do: validate(s, persona, spec)
  end

  # Runner options configure the GenAgent process, not the backend, and are
  # split off before the backend sees the rest.
  @runner_keys ["watchdog_ms"]

  defp validate(s, persona, agent) do
    {backend, options} = Persona.resolve(s.base, persona, agent)
    {runner, options} = Map.split(options, @runner_keys)

    case Map.fetch(s.backends, backend) do
      {:ok, spec} ->
        with {:ok, runner} <- runner_opts(runner),
             {:ok, opts} <- Backends.validate(spec, options),
             do: {:ok, {backend, spec.module, opts, runner}}

      :error ->
        {:error, {:unknown_backend, backend, Map.keys(s.backends)}}
    end
  end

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
      seq: s.seq
    }
  end

  defp notify(%{listener: nil} = s, _n), do: s

  # A pushed target with pid nil means the agent is not running and no
  # restart is under way (stopped, crashed past its limit, failed to launch).
  defp notify(s, n) do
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
        save(s)
        s

      {:error, _} ->
        %{s | crashed: MapSet.put(s.crashed, n)}
    end
  end

  # Starts the agent, resuming `sid` when there is one. A stored session that
  # cannot be resumed (backend without resume support, or a failed resume) must
  # not keep the agent from starting: log it and start fresh. The new session
  # id replaces the stale one when it is reported.
  defp start_resumed(_n, agent_opts, nil),
    do: GenAgent.start_agent(GenAgentServer.Agent, agent_opts)

  defp start_resumed(n, agent_opts, sid) do
    case GenAgent.start_agent(GenAgentServer.Agent, [{:resume, sid} | agent_opts]) do
      {:error, {:backend_start_failed, reason}} ->
        Logger.warning(
          "gen_agent_server: could not resume session #{GenAgentServer.PublicError.log_label(sid)} " <>
            "for #{GenAgentServer.PublicError.log_label(n)} " <>
            "(#{GenAgentServer.PublicError.describe(reason)}); starting a fresh session"
        )

        GenAgent.start_agent(GenAgentServer.Agent, agent_opts)

      other ->
        other
    end
  end

  # Returns the spec as launched, which the caller must store.
  defp launch(n, spec, s) do
    with {:ok, {backend, mod, opts, runner}} <- resolve_opts(s, spec) do
      spec = bind_session(spec, backend)

      agent_opts =
        runner ++
          [
            name: n,
            backend: mod,
            backend_opts: opts,
            backend_name: backend,
            agent_name: n,
            manager: self()
          ]

      case start_resumed(n, agent_opts, spec["session_id"]) do
        {:ok, pid} ->
          mon = Process.monitor(pid)

          {:ok,
           %{
             s
             | pids: Map.put(s.pids, n, pid),
               active_backends: Map.put(s.active_backends, n, backend),
               monitors: Map.put(s.monitors, mon, n),
               crashed: MapSet.delete(s.crashed, n)
           }, spec}

        {:error, {:backend_start_failed, r}} ->
          {:error, r}

        {:error, r} ->
          {:error, r}
      end
    end
  end

  defp halt(n, s) do
    case Map.pop(s.pids, n) do
      {nil, _} ->
        s

      {pid, pids} ->
        {mon, _} = Enum.find(s.monitors, {nil, nil}, fn {_m, name} -> name == n end)
        if mon, do: Process.demonitor(mon, [:flush])
        GenAgent.stop(n)
        wait_unregistered(n, pid)

        %{
          s
          | pids: pids,
            active_backends: Map.delete(s.active_backends, n),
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

  defp describe_persona(s, name, %{"options" => options} = persona) do
    names =
      case Persona.chain(s.personas, name) do
        {:ok, names} -> Enum.reverse(names)
        {:error, _} -> [name]
      end

    backend = Enum.find_value(names, &s.personas[&1]["backend"]) || s.base["backend"] || "claude"
    %{persona | "options" => Backends.redact_options(s.backends[backend], options)}
  end

  defp describe_persona(_s, _name, persona), do: persona

  defp describe(s, n, spec) do
    {backend, options} = resolve(s, spec)

    Map.merge(summary(s, n, spec), %{
      "options" => Backends.redact_options(s.backends[backend], spec["options"]),
      "backend" => backend,
      "effective_options" => Backends.redact_options(s.backends[backend], options),
      "session_id" => spec["session_id"]
    })
  end

  defp summary(s, n, spec) do
    {backend, _} = resolve(s, spec)
    status = (pid = s.pids[n]) && safe_status(pid)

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
      Map.has_key?(s.agents, n) or Map.has_key?(s.ephemeral, n) or Map.has_key?(s.quarantined, n)

  defp agents_using(s, p),
    do: for({a, spec} <- Map.merge(s.agents, s.ephemeral), spec["persona"] == p, do: a)

  defp personas_extending(s, p),
    do: Enum.sort(for({n, persona} <- s.personas, persona["extends"] == p, do: n))

  defp invalid_summary(name, entry),
    do: %{"name" => name, "state" => "invalid", "status" => "invalid", "reason" => entry.reason}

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

  defp save(s, reply) do
    case save(s) do
      :ok ->
        reply

      {:error, reason} ->
        result =
          case reply do
            :ok -> :ok
            {:ok, value} -> value
          end

        warning =
          "change applied but not persisted: #{GenAgentServer.PublicError.describe(reason)}"

        {:ok, result, [persisted: false, warning: warning]}
    end
  end

  defp save(%{store: {mod, ref}} = s) do
    agents =
      Enum.reduce(s.quarantined, s.agents, fn {name, entry}, acc ->
        Map.put(acc, name, entry.definition)
      end)

    state = %{"personas" => s.personas, "agents" => agents}

    state =
      if s.deleted_seeds == [],
        do: state,
        else: Map.put(state, "deleted_agent_seeds", s.deleted_seeds)

    case mod.save(ref, state) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "gen_agent_server: store save failed: #{GenAgentServer.PublicError.describe(reason)}"
        )

        {:error, reason}
    end
  end
end
