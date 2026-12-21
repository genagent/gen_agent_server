defmodule GenAgentServer.Jobs do
  @moduledoc false
  # Invocation lifecycle on top of GenAgent.Client.submit_with_completion/4.
  #
  #   queued -> running -> completed | failed | cancelled | interrupted
  #
  # Admission: a job stays "queued" here until it can be dispatched, then goes
  # "running". Dispatch requires (1) a free global slot (:max_concurrent turns
  # in flight), (2) a free slot for the agent's backend
  # (:max_concurrent_per_backend), and (3) no other job of ours in flight on
  # the same agent, so each agent runs our jobs one at a time in FIFO order.
  # Jobs of one agent never overtake each other.
  #
  # The manager pushes each agent's target (pid, launched backend, incarnation)
  # here, so dispatch never makes a blocking call to the manager. A job is bound
  # to the agent incarnation it was submitted to: if the name is stopped (and
  # perhaps created again), its queued jobs fail instead of reaching a different
  # agent. A job queued behind a crash waits for the restarted agent, and fails
  # if the manager gives up on it. The pending queue is bounded (:max_pending).
  #
  # Known limits: an agent that dies between the liveness check and the
  # submission fails that job as {:agent_down, _} rather than requeueing it.
  # See JobStore for recovery and best-effort interrupt semantics.
  #
  # Jobs live in a protected ETS table: reads never consume results. Terminal
  # jobs expire after :job_ttl_ms. Waiters block until a job finishes or their
  # timeout passes, then get the job as it stands. Stream events update
  # progress (event count, tool calls, last activity). Progress events are never saved individually.
  use GenServer

  alias GenAgent.Client
  alias GenAgentServer.{JobChanges, JobEvents, Scope, Usage}
  alias GenAgentServer.JobStore.Writer

  @terminal ~w(completed failed cancelled interrupted lost)
  @sweep_ms 30_000
  @orphan_grace_ms 2_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  def table(name), do: :"#{name}.table"

  def new_id, do: "job_" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))

  def task_retry(name, id, task_id), do: GenServer.call(name, {:task_retry, id, task_id})

  def lookup_task_retry(jobs, id, task_id, token),
    do: GenServer.cast(jobs, {:lookup_task_retry, id, task_id, self(), token})

  def hold_task_stop(name, id, task_id, kind, token),
    do: GenServer.call(name, {:hold_task_stop, id, task_id, kind, token})

  def finish_task_stop(name, id, token, cancel?),
    do: GenServer.cast(name, {:finish_task_stop, id, token, cancel?})

  def hold_task_close(name, task_id, agent, incarnation, token, ack \\ nil),
    do: GenServer.call(name, {:hold_task_close, task_id, agent, incarnation, token, ack})

  def finish_task_close(name, task_id, token),
    do: GenServer.cast(name, {:finish_task_close, task_id, token})

  def recover_task_stops(name), do: GenServer.cast(name, {:recover_task_stops, self()})

  def retire_closed_task_agent(name, task_id, agent, incarnation),
    do: GenServer.cast(name, {:retire_closed_task_agent, self(), task_id, agent, incarnation})

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    # Public so the job store writer can put an accepted job's row in before
    # it answers the caller (#209). Only Jobs and that writer write to it.
    table = :ets.new(table(name), [:named_table, :set, :public, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    manager = Keyword.fetch!(opts, :manager)
    task_close_table = opts[:task_close_table]

    state = %{
      writer: Keyword.fetch!(opts, :writer),
      vm_stopping?:
        Keyword.get(opts, :vm_stopping?, fn -> match?({:stopping, _}, :init.get_status()) end),
      table: table,
      # This incarnation's table by id: the writer's insert into it fails once
      # this process is gone, even if a successor made a table of the same name.
      table_id: :ets.whereis(table),
      # The writer's claims table by id, for the same reason: an arbiter
      # started for an earlier writer must not claim in its successor's.
      claims_id: claims_id(Keyword.fetch!(opts, :writer)),
      manager: manager,
      usage: Keyword.fetch!(opts, :usage),
      # The task process, told about finished jobs when tasks are enabled.
      tasks: opts[:tasks],
      ttl: Keyword.get(opts, :job_ttl_ms, 3_600_000),
      # DateTime.utc_now(), which stamps completed jobs, uses the OS wall clock.
      expiry_clock: &System.os_time/1,
      max_jobs: Keyword.get(opts, :max_jobs, 1_000),
      limit: Keyword.get(opts, :max_concurrent, 8),
      backend_limits: Keyword.get(opts, :max_concurrent_per_backend, %{}),
      max_pending: Keyword.get(opts, :max_pending, 1_000),
      # Delegation limits (nil: unlimited). Depth counts parent_job links from
      # the root (a top-level job is depth 0); children counts the jobs
      # created with one job as their parent_job.
      max_depth: limit!(opts, :max_delegation_depth),
      max_children: limit!(opts, :max_delegation_children),
      store_timeout: store_timeout!(opts),
      runner_job_visibility: Keyword.get(opts, :runner_job_visibility, :reachable),
      targets: %{},
      target_mons: %{},
      # name => {seq, removed_at_ms} for removed agents, so a late push for a
      # removed name is not mistaken for news. Pruned by the sweep.
      tombstones: %{},
      cancelling: %{},
      pending: [],
      task_stop_holds: %{},
      task_close_table: task_close_table,
      closing_agents:
        if(task_close_table, do: Map.new(:ets.tab2list(task_close_table)), else: %{}),
      inflight: %{},
      busy: MapSet.new(),
      refs: %{},
      monitors: %{},
      changes: JobChanges.new(),
      event_logs: %{},
      # Our monitor ref => {pid, subscription ref} for job change subscribers.
      subscribers: %{},
      # Job id => caller monitors. Each monitor owns one wait, even across jobs.
      waiters: %{},
      waiter_jobs: %{},
      # Submits whose acceptance the writer is deciding: id => %{job, priv,
      # lineage}. The writer or the deadline answers the caller; we hear which
      # and only then queue the job (or release its delegation slot).
      accepting: %{},
      # Settled jobs whose outcome write is out: id => {deadline timer, job,
      # priv, agent held busy?}. The table keeps the job as it was, and
      # everyone hears of the outcome, once it is written.
      settling: %{}
    }

    case Writer.load(state.writer) do
      {:ok, records} -> {:ok, Enum.reduce(records, state, &recover/2), {:continue, :subscribe}}
      {:error, reason} -> {:stop, {:job_store_load_failed, reason}}
    end
  end

  defp recover(record, s) do
    # Records written before lineage existed are top-level jobs; before job
    # labels, they carry none.
    job =
      Map.merge(
        %{"parent_job" => nil, "root_job" => nil, "depth" => 0, "labels" => %{}},
        record["job"]
      )

    id = job["id"]

    priv = %{
      created_by: if(record["created_by"] == "runner", do: :runner, else: :admin),
      error_code: record["error_code"],
      revision: record["revision"],
      incarnation: record["incarnation"],
      target_ephemeral: record["target_ephemeral"],
      task: record["task"] == true,
      task_id: record["task_id"],
      principal: record["principal"],
      runner_labels: record["runner_labels"] == true,
      event_cursor: {JobEvents.epoch(), true},
      last_event: nil,
      submitted: nil,
      dispatched: nil
    }

    if job["status"] in @terminal do
      :ets.insert(s.table, {id, job, priv})
      s
    else
      lost =
        Map.merge(job, %{
          "status" => "lost",
          "finished_at" => now(),
          "error" => "lost",
          "error_info" => nil,
          "usage" => nil,
          "cost_usd" => nil,
          "result" => nil
        })

      priv = %{priv | error_code: "lost"}
      :ets.insert(s.table, {id, lost, priv})
      Writer.put(s.writer, lost, priv)
      record_change(s, id, "lost")
    end
  end

  # Asynchronous: until the snapshot arrives, submits fall back to the caller's
  # lookup like any unknown agent.
  @impl true
  def handle_continue(:subscribe, s) do
    GenServer.cast(s.manager, {:subscribe, self()})
    {:noreply, s}
  end

  # A limit that is not a non-negative integer would silently never apply.
  defp limit!(opts, key) do
    case Keyword.get(opts, key) do
      nil ->
        nil

      n when is_integer(n) and n >= 0 ->
        n

      other ->
        raise ArgumentError,
              "#{key} must be a non-negative integer or nil, got: #{inspect(other)}"
    end
  end

  # ------------------------------------------------------------------ calls
  @impl true
  # The lineage check alone, so run can refuse before starting an agent. The
  # check at submit still decides.
  def handle_call({:check_lineage, meta}, _from, s) do
    {:reply, with({:ok, _} <- lineage(s, meta), do: :ok), s}
  end

  # For an agent we have no target for, the caller looks it up in the manager
  # and resubmits with it (meta.target); it is applied only if newer than
  # what we know.
  # Each refusal reason is one cond clause, checked in order.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def handle_call({:submit, agent, prompt, meta}, from, s) do
    looked_up = meta[:target]
    s = if looked_up, do: apply_target(s, agent, looked_up), else: s
    target = s.targets[agent]
    checked = lineage(s, meta)
    retry_id = meta[:task_retry_id]

    cond do
      is_nil(target) and is_nil(looked_up) ->
        {:reply, {:error, :lookup_needed}, s}

      # Gone, or replaced by another agent of the same name since the lookup
      # or since the caller learned which agent it means.
      is_nil(target) or replaced?(looked_up, target) or
          meta[:incarnation] not in [nil, target.incarnation] ->
        {:reply, {:error, {:unknown_agent, agent}}, s}

      # Runner access is checked here, against the target this operation acts
      # on, and again at dispatch.
      meta[:actor] == :runner and target.runner_access != true ->
        {:reply, {:error, {:unknown_agent, agent}}, s}

      # A task agent is steered by admins (task_message); its session holds
      # the task's report key.
      meta[:actor] == :runner and target[:task] == true ->
        {:reply, {:error, {:unknown_agent, agent}}, s}

      # A scoped principal is a runner that reaches only its scope.
      match?(%Scope{}, meta[:scope]) and not Scope.reaches?(meta[:scope], agent, target) ->
        {:reply, {:error, {:unknown_agent, agent}}, s}

      queued_count(s) + map_size(s.accepting) >= s.max_pending ->
        {:reply, {:error, {:queue_full, s.max_pending}}, s}

      match?({:error, _}, checked) ->
        {:reply, checked, s}

      retry_id && used_job_id?(s, retry_id) ->
        {:reply, {:error, :server_unavailable}, s}

      true ->
        {:ok, lineage} = checked
        id = retry_id || new_job_id(s)

        job = %{
          "id" => id,
          "agent" => agent,
          "persona" => target.persona,
          "backend" => target.backend,
          "status" => "queued",
          "prompt" => preview(meta[:preview] || prompt),
          "ephemeral" => target.ephemeral or meta[:ephemeral] == true,
          "label" => meta[:label],
          # The agent's labels when the job was submitted: a snapshot, kept
          # after the agent changes or is gone (run agents are disposed).
          "labels" => target[:labels] || %{},
          "parent_job" => lineage.parent_job,
          "root_job" => lineage.root_job,
          "depth" => lineage.depth,
          "submitted_at" => now(),
          "started_at" => nil,
          "finished_at" => nil,
          "progress" => %{
            "events" => 0,
            "tool_calls" => 0,
            "last_activity" => nil,
            "first_event_at" => nil,
            "last_event_at" => nil
          },
          "result" => nil,
          "usage" => nil,
          "cost_usd" => nil,
          "error" => nil,
          "error_info" => nil
        }

        priv = %{
          created_by: if(meta[:actor] == :runner, do: :runner, else: :admin),
          # The scoped principal that created the job (persisted by the job
          # store, never part of a response) and its scope, checked again at
          # dispatch (not persisted: a queued job does not survive a restart).
          principal: meta[:scope] && meta[:scope].name,
          scope: meta[:scope],
          # Whether runners may see and filter the job's labels: they could
          # read the agent's labels when the job was submitted.
          runner_labels: target[:runner_access] == true,
          prompt: prompt,
          incarnation: target.incarnation,
          target_ephemeral: target.ephemeral,
          task: target[:task] == true,
          task_id: meta[:task_id],
          task_retry?: is_binary(retry_id),
          revision: target[:revision],
          ref: nil,
          pid: nil,
          mon: nil,
          submitted: System.monotonic_time(),
          dispatched: nil,
          last_event: nil,
          event_cursor: {JobEvents.epoch(), false},
          usage: nil,
          cost_usd: nil
        }

        # Acceptance is an acknowledged write: a job the caller is told about
        # is on disk first. The writer decides it and answers the caller
        # itself, or a deadline process refuses it at the caller's deadline,
        # so the answer never waits on this process's mailbox (#209). Dispatch
        # can fail immediately during shutdown, when we deliberately skip
        # saving the failure, so the acceptance write always comes first.
        now = System.monotonic_time(:millisecond)
        wait = (meta[:sent_at] || now) + s.store_timeout - now

        cond do
          is_nil(s.writer) ->
            {:reply, {:ok, id}, s |> count_child(lineage) |> accept(id, job, priv)}

          # The caller has already waited out its deadline: nothing to write.
          wait <= 0 ->
            {:reply, {:error, :job_store_unavailable}, s}

          true ->
            # The delegation slot is reserved now, so concurrent submits
            # cannot overrun the limit; released if the write is refused.
            s = count_child(s, lineage)

            {arbiter, claim} =
              Writer.start_arbiter(s.claims_id, id, from, {self(), s.table_id}, wait)

            Writer.accept(s.writer, %{
              id: id,
              job: job,
              priv: priv,
              from: from,
              row: {id, job, priv},
              table: s.table_id,
              jobs: self(),
              arbiter: arbiter,
              claim: claim
            })

            entry = %{job: job, priv: priv, lineage: lineage}
            {:noreply, %{s | accepting: Map.put(s.accepting, id, entry)}}
        end
    end
  end

  def handle_call({:task_retry, id, task_id}, _from, s) do
    {:reply, retry_status(s, id, task_id), s}
  end

  def handle_call({:hold_task_stop, id, task_id, kind, token}, {owner, _}, s) do
    if Process.whereis(s.tasks) == owner do
      grant_task_stop_hold(s, id, task_id, {owner, token, kind})
    else
      {:reply, :not_pending, s}
    end
  end

  def handle_call({:hold_task_close, task_id, agent, incarnation, token, ack}, {owner, _}, s) do
    if Process.whereis(s.tasks) == owner and not is_map_key(s.closing_agents, task_id) do
      hold = %{owner: owner, token: token, agent: agent, incarnation: incarnation, ack: ack}
      if s.task_close_table, do: :ets.insert(s.task_close_table, {task_id, hold})
      {:reply, :ok, put_in(s.closing_agents[task_id], hold)}
    else
      {:reply, {:error, :server_unavailable}, s}
    end
  end

  def handle_call(:capacity, _from, s) do
    by_backend = Enum.frequencies(Map.values(s.inflight))

    {:reply,
     %{
       "max_concurrent" => s.limit,
       "max_concurrent_per_backend" => s.backend_limits,
       "running" => map_size(s.inflight),
       "running_by_backend" => by_backend,
       "queued" => queued_count(s)
     }, s}
  end

  def handle_call({:monitor, role, limit}, _from, s) do
    {:reply, GenAgentServer.Monitor.snapshot(s, role, limit, @terminal), s}
  end

  def handle_call({:job_changes, cursor, limit}, _from, s) do
    result =
      case cursor do
        :error -> change_snapshot(s, limit)
        :oldest -> JobChanges.oldest(s.changes, limit)
        {:ok, cursor} -> JobChanges.page(s.changes, cursor, limit)
      end

    reply =
      case result do
        :stale -> Map.put(change_snapshot(s, limit), "resync_required", true)
        reply -> reply
      end

    {:reply, reply, s}
  end

  def handle_call({:job_events, id, cursor, limit, role}, _from, s) do
    owner = Map.put(event_owner(role), :event_cursor, :"$2")
    match = {{id, %{"status" => :"$1"}, owner}, [], [{{:"$1", :"$2"}}]}

    result =
      case :ets.select(s.table, [match]) do
        [{status, event_cursor}] ->
          with {:ok, page} <- JobEvents.page(s.event_logs[id], event_cursor, cursor, limit),
               do: {:ok, Map.merge(page, %{"job_id" => id, "status" => status})}

        [] ->
          {:error, {:unknown_job, id}}
      end

    {:reply, result, s}
  end

  # `ref` is the subscriber's own monitor of this process, created with an
  # alias: changes are sent to the alias, so they stop the moment the
  # subscriber demonitors, and a restart and the changes share one ref.
  # With `:oldest`, every retained transition comes with the snapshot, so the
  # caller holds one unbroken chain from the earliest point still kept.
  def handle_call({:subscribe_changes, pid, ref, limit, start}, _from, s) do
    mon = Process.monitor(pid)
    s = %{s | subscribers: Map.put(s.subscribers, mon, {pid, ref})}
    reply = change_snapshot(s, limit)

    reply =
      case start do
        :now ->
          reply

        :oldest ->
          {changes, complete} = JobChanges.retained(s.changes)
          Map.merge(reply, %{"changes" => changes, "complete" => complete})
      end

    {:reply, {:ok, ref, reply}, s}
  end

  def handle_call({:unsubscribe_changes, pid, ref}, _from, s),
    do: {:reply, :ok, unsubscribe(s, pid, ref)}

  def handle_call({:await, id, timeout}, from, s) do
    case lookup(s, id) do
      nil ->
        {:reply, {:error, {:unknown_job, id}}, s}

      %{"status" => st} = job when st in @terminal ->
        {:reply, {:ok, job}, s}

      _job ->
        {:noreply, add_waiter(s, [id], [id], :single, timeout, from)}
    end
  end

  def handle_call({:await_many, ids, mode, deadline}, from, s) do
    case snapshots(s, ids) do
      {:ok, jobs} = result ->
        pending = for %{"id" => id, "status" => status} <- jobs, status not in @terminal, do: id
        timeout = max(0, deadline - System.monotonic_time(:millisecond))

        if timeout == 0 or pending == [] or (mode == :any and length(pending) < length(ids)) do
          {:reply, result, s}
        else
          {:noreply, add_waiter(s, ids, pending, mode, timeout, from)}
        end

      {:error, _} = error ->
        {:reply, error, s}
    end
  end

  # A cancel from the facade, with when it was sent (#209). A cancel can wait
  # on the agent (cancel_request, interrupt_request) and then on the outcome
  # write; at the caller's deadline it hears the job as it stands instead, so
  # it gets a reply inside the facade's call timeout.
  def handle_call({:cancel_at, msg, sent_at}, from, s) when elem(msg, 0) == :cancel do
    wait = max(sent_at + s.store_timeout - System.monotonic_time(:millisecond), 0)
    Process.send_after(self(), {:cancel_deadline, elem(msg, 1), from}, wait)
    handle_call(msg, from, s)
  end

  # A runner may cancel only jobs of agents it can reach, decided here against
  # the current target; anything else looks like an unknown job.
  # A scoped principal may cancel its own jobs, and jobs it can read: those of
  # the agent launch its scope reaches now (same incarnation).
  def handle_call({:cancel, id, {:scoped, scope}}, from, s) do
    case row(s, id) do
      [{_, %{"agent" => agent, "status" => st}, priv}] ->
        reachable? =
          case s.targets[agent] do
            nil ->
              st in @terminal and not priv.task and priv[:principal] == scope.name

            target ->
              priv[:principal] == scope.name or
                (Scope.reaches?(scope, agent, target) and
                   priv.incarnation == target.incarnation)
          end

        if reachable?,
          do: handle_call({:cancel, id}, from, s),
          else: {:reply, {:error, {:unknown_job, id}}, s}

      _ ->
        {:reply, {:error, {:unknown_job, id}}, s}
    end
  end

  def handle_call({:cancel, id, :runner}, from, s) do
    case row(s, id) do
      [{_, %{"agent" => agent, "status" => st}, priv}] ->
        reachable? = runner_reaches?(s.runner_job_visibility, s.targets[agent], st, priv)

        if reachable?,
          do: handle_call({:cancel, id}, from, s),
          else: {:reply, {:error, {:unknown_job, id}}, s}

      _ ->
        {:reply, {:error, {:unknown_job, id}}, s}
    end
  end

  # Settled, its outcome write still out: hear of it once written.
  def handle_call({:cancel, id}, from, s) when is_map_key(s.settling, id),
    do: {:noreply, add_canceller(s, id, from)}

  def handle_call({:cancel, id}, from, s) do
    case :ets.lookup(s.table, id) do
      [] ->
        {:reply, {:error, {:unknown_job, id}}, s}

      [{_, %{"status" => st} = job, _}] when st in @terminal ->
        {:reply, {:ok, job}, s}

      [{_, job, %{ref: nil}}] ->
        {admission, accepting} = Map.pop(s.accepting, id)
        s = remove_cancelled_pending(%{s | accepting: accepting}, id, admission)
        # The writer's row can be readable before the queue notification.
        s = if admission, do: record_submission(s, id, job), else: s

        s = complete(s, id, "cancelled", nil, :cancelled)

        if is_map_key(s.settling, id),
          do: {:noreply, add_canceller(s, id, from)},
          else: {:reply, {:ok, lookup(s, id)}, s}

      [{_, _job, %{ref: ref, pid: pid}}] ->
        # A request still queued inside the agent is removed; the in-flight one
        # is interrupted. The agent may be stuck in a callback, so the calls run
        # outside this process and report back; the slot stays held until the
        # job settles.
        me = self()

        spawn(fn -> send(me, {:cancel_result, id, ref, from, cancel_in_agent(pid, ref)}) end)

        {:noreply, %{s | cancelling: Map.update(s.cancelling, id, [from], &[from | &1])}}
    end
  end

  # --------------------------------------------------------------- messages
  # From a subscribe call that exited in the caller (a timeout, say).
  @impl true
  def handle_cast({:unsubscribe_changes, pid, ref}, s), do: {:noreply, unsubscribe(s, pid, ref)}

  def handle_cast({:lookup_task_retry, id, task_id, pid, token}, s) do
    send(pid, {:task_retry_lookup, task_id, id, token, retry_status(s, id, task_id)})
    {:noreply, s}
  end

  def handle_cast({:finish_task_stop, id, token, cancel?}, s) do
    case {s.task_stop_holds[id], s.accepting[id]} do
      {%{task_stop: {_owner, ^token, _kind}} = entry, _} ->
        s = %{s | task_stop_holds: Map.delete(s.task_stop_holds, id)}
        {:noreply, release_held_job(s, id, entry, cancel?)}

      {nil, %{task_stop: {_owner, ^token, _kind}} = entry} ->
        released = entry |> Map.delete(:task_stop) |> Map.put(:cancel_before_dispatch, cancel?)
        {:noreply, put_in(s.accepting[id], released)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_cast({:finish_task_close, task_id, token}, s) do
    case s.closing_agents[task_id] do
      %{token: ^token} ->
        if s.task_close_table, do: :ets.delete(s.task_close_table, task_id)
        s = %{s | closing_agents: Map.delete(s.closing_agents, task_id)}
        {:noreply, dispatch_pending(s)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_cast({:recover_task_stops, tasks}, s) do
    if Process.whereis(s.tasks) == tasks do
      for {task_id, %{owner: owner, token: token, ack: ack}} <- s.closing_agents,
          owner != tasks do
        send(tasks, {:recover_task_close, task_id, token, ack})
      end

      for {id, %{task_stop: {owner, token, kind}, priv: %{task_id: task_id}}} <-
            Map.merge(s.accepting, s.task_stop_holds),
          owner != tasks do
        send(tasks, {:recover_task_stop, task_id, id, kind, token})
      end
    end

    {:noreply, s}
  end

  def handle_cast({:retire_closed_task_agent, tasks, task_id, agent, incarnation}, s) do
    # A surviving close hold owns retirement and interrupts any running job first.
    if Process.whereis(s.tasks) == tasks and not is_map_key(s.closing_agents, task_id) do
      GenServer.cast(s.manager, {:retire_task_agent, agent, incarnation})
    end

    {:noreply, s}
  end

  defp unsubscribe(s, pid, ref) do
    case Enum.find(s.subscribers, fn {_, sub} -> sub == {pid, ref} end) do
      nil ->
        s

      {mon, _} ->
        Process.demonitor(mon, [:flush])
        %{s | subscribers: Map.delete(s.subscribers, mon)}
    end
  end

  @impl true
  def handle_info({:gen_agent, :admission, _name, _ref, :ok}, s),
    do: {:noreply, s}

  def handle_info({:gen_agent, :admission, _name, ref, {:error, reason}}, s),
    do: {:noreply, settle(s, ref, "failed", nil, {:rejected, reason})}

  def handle_info({:gen_agent, :event, _name, ref, event}, s) do
    s =
      with id when is_binary(id) <- s.refs[ref],
           [{_, job, priv}] <- :ets.lookup(s.table, id) do
        record_event(s, id, job, priv, event)
      else
        _ -> s
      end

    {:noreply, s}
  end

  def handle_info({:gen_agent, :completion, _name, ref, {:ok, resp}}, s) do
    result = %{
      "text" => resp.text,
      "usage" => jsonable(resp.usage),
      "duration_ms" => resp.duration_ms,
      "model" => resp.model,
      "session_id" => resp.session_id
    }

    {:noreply, settle(s, ref, "completed", result, nil)}
  end

  def handle_info({:gen_agent, :completion, _name, ref, {:error, reason}}, s) do
    # The managed agent's pre_turn hook skips only for an unavailable cwd.
    reason = if reason == :pre_turn_skipped, do: :cwd_missing, else: reason

    status =
      case reason do
        :interrupted -> "interrupted"
        :cancelled -> "cancelled"
        _ -> "failed"
      end

    {:noreply, settle(s, ref, status, nil, reason)}
  end

  # Callers still waiting were not answered by settlement (complete/5 answers
  # them with the terminal job). An accepted interrupt reports "cancelling";
  # anything else reports the job as it stands, with what the agent said.
  def handle_info({:cancel_result, id, ref, from, result}, s) do
    s = if result == {:ok, :cancelled}, do: settle(s, ref, "cancelled", nil, :cancelled), else: s
    # Each worker answers its own caller, if settlement has not already.
    waiting = Map.get(s.cancelling, id, [])
    froms = Enum.filter(waiting, &(&1 == from))

    cancelling =
      case List.delete(waiting, from) do
        [] -> Map.delete(s.cancelling, id)
        rest -> Map.put(s.cancelling, id, rest)
      end

    job =
      case {lookup(s, id), result} do
        {nil, _} -> nil
        {%{"status" => st} = job, _} when st in @terminal -> job
        {job, {:interrupt, {:ok, :accepted}}} -> %{job | "status" => "cancelling"}
        {job, other} -> Map.put(job, "cancel_result", GenAgentServer.PublicError.describe(other))
      end

    reply = if job, do: {:ok, job}, else: {:error, {:unknown_job, id}}

    # A cancel that settled the job hears of it once the outcome is written.
    if is_map_key(s.settling, id) do
      {:noreply, Enum.reduce(froms, %{s | cancelling: cancelling}, &add_canceller(&2, id, &1))}
    else
      Enum.each(froms, &GenServer.reply(&1, reply))
      {:noreply, %{s | cancelling: cancelling}}
    end
  end

  # A cancel still waiting at its deadline hears the job as it stands: an
  # interrupt in progress reads "cancelling". Already answered: nothing to do.
  def handle_info({:cancel_deadline, id, from}, s) do
    waiting = Map.get(s.cancelling, id, [])

    if from in waiting do
      # "cancelling" only while an interrupt is out to the agent; a job whose
      # outcome write is out reads as it stands until that outcome is announced.
      reply =
        case :ets.lookup(s.table, id) do
          [] ->
            {:error, {:unknown_job, id}}

          [{_, %{"status" => st} = job, priv}] ->
            interrupting? =
              st not in @terminal and not is_nil(priv.ref) and not is_map_key(s.settling, id)

            if interrupting?, do: {:ok, %{job | "status" => "cancelling"}}, else: {:ok, job}
        end

      GenServer.reply(from, reply)

      cancelling =
        case List.delete(waiting, from) do
          [] -> Map.delete(s.cancelling, id)
          rest -> Map.put(s.cancelling, id, rest)
        end

      {:noreply, %{s | cancelling: cancelling}}
    else
      {:noreply, s}
    end
  end

  # The writer accepted the job and answered its caller (#209); its row is
  # already in the table. Queue it.
  def handle_info({:accepted, id}, s), do: {:noreply, promote(s, id)}

  # The caller heard job_store_unavailable and the record is deleted: release
  # the delegation slot.
  def handle_info({:accept_refused, id}, s) do
    case Map.pop(s.accepting, id) do
      {nil, _} ->
        {:noreply, s}

      {entry, accepting} ->
        notify_retry_decided(s, entry.priv, id)
        s = uncount_child(%{s | accepting: accepting}, entry.lineage)

        # A refusal has no queue position. Keep its hold so the saved task
        # state still decides whether to release a close's incarnation gate.
        s =
          case entry do
            %{task_stop: _} ->
              put_in(s.task_stop_holds[id], Map.put(entry, :refused?, true))

            _ ->
              s
          end

        {:noreply, s}
    end
  end

  # Whichever comes first, the ack or the deadline, announces; the other finds
  # nothing left to do.
  def handle_info({:job_store_ack, {:settle, id}, _result}, s), do: {:noreply, announce(s, id)}
  def handle_info({:settle_deadline, id}, s), do: {:noreply, announce(s, id)}

  # After a Jobs restart the snapshot can hold run agents whose jobs died with
  # the old table. A run being set up right now has no job yet either, so
  # wait a moment and dispose only of those that still have none.
  def handle_info({:agent_snapshot, targets}, s) do
    s = Enum.reduce(targets, s, fn {n, t}, s -> apply_target(s, n, t) end)
    runs = for {n, %{ephemeral: true, incarnation: inc}} <- targets, do: {n, inc}
    if runs != [], do: Process.send_after(self(), {:dispose_orphans, runs}, @orphan_grace_ms)
    {:noreply, dispatch_pending(s)}
  end

  def handle_info({:dispose_orphans, runs}, s) do
    claimed =
      for {_, %{"agent" => n, "status" => st}, %{incarnation: inc}} <- :ets.tab2list(s.table),
          st not in @terminal,
          into: MapSet.new(),
          do: {n, inc}

    # A job whose acceptance write is out has no row yet, but claims its agent.
    claimed =
      Enum.reduce(s.accepting, claimed, fn {_, e}, acc ->
        MapSet.put(acc, {e.job["agent"], e.priv.incarnation})
      end)

    for {n, inc} = run <- runs,
        not MapSet.member?(claimed, run),
        do: spawn(fn -> GenServer.call(s.manager, {:agent_dispose, n, inc}) end)

    {:noreply, s}
  end

  def handle_info({:agent_target, n, target}, s),
    do: {:noreply, s |> apply_target(n, target) |> dispatch_pending()}

  def handle_info({:agent_removed, n, seq}, s) do
    if newer?(s, n, seq) do
      s = %{s | tombstones: Map.put(s.tombstones, n, {seq, now_ms()})}
      {:noreply, s |> put_target(n, nil) |> dispatch_pending()}
    else
      {:noreply, s}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, s) when is_map_key(s.subscribers, mon),
    do: {:noreply, %{s | subscribers: Map.delete(s.subscribers, mon)}}

  def handle_info({:DOWN, mon, :process, _pid, _reason}, s) when is_map_key(s.waiter_jobs, mon) do
    {_waiter, s} = remove_waiter(s, mon)
    {:noreply, s}
  end

  def handle_info({:DOWN, mon, :process, pid, _reason}, s) when is_map_key(s.target_mons, mon) do
    {n, mons} = Map.pop(s.target_mons, mon)
    s = %{s | target_mons: mons}

    # Hold the agent's jobs until the manager reports the outcome.
    s =
      case s.targets[n] do
        %{pid: ^pid} = t -> %{s | targets: Map.put(s.targets, n, %{t | pid: :restarting})}
        _ -> s
      end

    {:noreply, s}
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, s) do
    case Map.pop(s.monitors, mon) do
      {nil, _} ->
        {:noreply, s}

      {id, monitors} ->
        s = %{s | monitors: monitors}

        case lookup(s, id) do
          %{"status" => st} when st not in @terminal ->
            [{_, _, %{ref: ref}}] = :ets.lookup(s.table, id)
            {:noreply, settle(s, ref, "failed", nil, {:agent_down, reason})}

          _ ->
            {:noreply, s}
        end
    end
  end

  def handle_info({:await_timeout, monitor}, s) do
    {waiter, s} = remove_waiter(s, monitor)
    if waiter, do: GenServer.reply(waiter.from, waiter_reply(s, waiter))
    {:noreply, s}
  end

  def handle_info(:sweep, s) do
    cutoff = s.expiry_clock.(:millisecond) - s.ttl

    terminal =
      for {id, %{"status" => st, "finished_at" => f}, _} <- :ets.tab2list(s.table),
          st in @terminal,
          do: {id, f}

    expired = for {id, f} <- terminal, to_ms(f) <= cutoff, do: id
    overflow = max(:ets.info(s.table, :size) - length(expired) - s.max_jobs, 0)

    oldest =
      terminal
      |> Enum.reject(fn {id, _} -> id in expired end)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.take(overflow)
      |> Enum.map(&elem(&1, 0))

    removed = expired ++ oldest
    Enum.each(removed, &:ets.delete(s.table, &1))
    s = Enum.reduce(removed, s, &expire_waiters(&2, &1))
    Writer.sweep(s.writer, removed, :ets.info(s.table, :size))
    stale = now_ms() - 60_000
    tombstones = Map.reject(s.tombstones, fn {_, {_, at}} -> at < stale end)

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, %{s | tombstones: tombstones, event_logs: Map.drop(s.event_logs, removed)}}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ----------------------------------------------------------------- helpers
  defp queued_count(s) do
    # Cancelled or expired holds keep their position without using a slot.
    # Refused holds were never in the queue.
    held_without_job =
      Enum.count(s.task_stop_holds, fn
        {_id, %{refused?: true}} -> false
        {id, _} -> not match?([{_, %{"status" => "queued"}, _}], row(s, id))
      end)

    length(s.pending) - held_without_job
  end

  defp remove_cancelled_pending(s, id, %{task_stop: _} = admission) do
    # The writer accepted it, but Jobs has not handled the queue notification yet.
    %{s | task_stop_holds: Map.put(s.task_stop_holds, id, admission), pending: s.pending ++ [id]}
  end

  defp remove_cancelled_pending(s, id, _admission) when is_map_key(s.task_stop_holds, id), do: s

  defp remove_cancelled_pending(s, id, _admission),
    do: %{s | pending: List.delete(s.pending, id)}

  defp grant_task_stop_hold(s, id, task_id, {_, _, kind} = hold) do
    case {s.task_stop_holds[id], s.accepting[id], row(s, id)} do
      {%{}, _, _} ->
        {:reply, {:error, :server_unavailable}, s}

      {nil, %{task_stop: _}, _} ->
        {:reply, {:error, :server_unavailable}, s}

      {nil, %{priv: %{task_id: ^task_id} = priv} = entry, _}
      when kind == :current_job or priv.task_retry? == true ->
        {:reply, :ok, put_in(s.accepting[id], Map.put(entry, :task_stop, hold))}

      {nil, nil, [{_, %{"status" => "queued"} = job, %{task_id: ^task_id} = priv}]}
      when kind == :current_job ->
        # The job is already in pending. Leave it in place until the task write ends.
        entry = %{job: job, priv: priv, task_stop: hold}
        {:reply, :ok, put_in(s.task_stop_holds[id], entry)}

      _ ->
        {:reply, :not_pending, s}
    end
  end

  defp retry_status(s, id, task_id) do
    case {:ets.lookup(s.table, id), s.task_stop_holds[id] || s.accepting[id]} do
      {_, %{task_stop: _, priv: %{task_id: ^task_id}}} -> :accepting
      {[{^id, job, %{task_id: ^task_id} = priv}], _} -> {:ok, job, priv[:error_code]}
      {[], %{priv: %{task_id: ^task_id}}} -> :accepting
      _ -> :missing
    end
  end

  defp new_job_id(s) do
    id = new_id()

    if used_job_id?(s, id), do: new_job_id(s), else: id
  end

  defp used_job_id?(s, id),
    do:
      is_map_key(s.accepting, id) or is_map_key(s.task_stop_holds, id) or :ets.member(s.table, id)

  defp event_owner(:admin), do: %{}
  defp event_owner(:runner), do: %{created_by: :runner, principal: nil}
  defp event_owner({:scoped, scope}), do: %{principal: scope.name}

  defp record_event(s, id, job, priv, event) do
    first? = job["progress"]["events"] == 0
    received = System.monotonic_time()
    job = progress(job, event)
    priv = priv |> Map.put(:last_event, received) |> capture_usage(event)
    :ets.insert(s.table, {id, job, priv})

    if first? do
      emit(:first_event, job, %{
        duration_ms: elapsed_ms(priv.submitted, received),
        dispatch_to_first_event_ms: elapsed_ms(priv.dispatched, received)
      })
    end

    log =
      JobEvents.record(s.event_logs[id], Map.get(event, :kind), job["progress"]["last_event_at"])

    %{s | event_logs: Map.put(s.event_logs, id, log)}
  end

  defp change_snapshot(s, limit) do
    %{
      "snapshot" => GenAgentServer.Monitor.snapshot(s, :admin, limit, @terminal),
      "cursor" => JobChanges.cursor(s.changes)
    }
  end

  defp record_change(s, id, status) do
    # The job's label snapshot, so a host can route a change without a read.
    # Selected, not looked up: copies only the labels, not the job row.
    labels =
      case :ets.select(s.table, [{{id, %{"labels" => :"$1"}, :_}, [], [:"$1"]}]) do
        [labels] -> labels
        [] -> %{}
      end

    s = %{s | changes: JobChanges.record(s.changes, id, status, labels)}

    if map_size(s.subscribers) > 0 do
      change = %{
        "id" => id,
        "status" => status,
        "labels" => labels,
        "cursor" => JobChanges.cursor(s.changes)
      }

      Enum.each(s.subscribers, fn {_, {_pid, ref}} -> send(ref, {:job_change, ref, change}) end)
    end

    s
  end

  defp lookup(s, id) do
    case :ets.lookup(s.table, id) do
      [{_, job, _}] -> job
      [] -> nil
    end
  end

  defp capture_usage(priv, %{kind: :usage, data: data}),
    do: %{priv | usage: jsonable(data), cost_usd: cost_usd(data) || priv.cost_usd}

  defp capture_usage(priv, %{kind: :result, data: data}),
    do: %{priv | cost_usd: cost_usd(data) || priv.cost_usd}

  defp capture_usage(priv, %{kind: :error, data: %{reason: reason}}),
    do: %{priv | cost_usd: cost_usd(reason) || priv.cost_usd}

  defp capture_usage(priv, _event), do: priv

  defp cost_usd(%GenAgent.Backend.Error{raw: raw}), do: cost_usd(raw)
  defp cost_usd(%_{}), do: nil

  defp cost_usd(data) when is_map(data) do
    cost = data[:cost_usd] || data["cost_usd"]
    if is_number(cost), do: cost
  end

  defp cost_usd(_data), do: nil

  defp progress(job, event) do
    kind = Map.get(event, :kind)
    timestamp = now()
    p = job["progress"]

    p = %{
      p
      | "events" => p["events"] + 1,
        "first_event_at" => p["first_event_at"] || timestamp,
        "last_event_at" => timestamp
    }

    p =
      case kind do
        :tool_use ->
          %{
            p
            | "tool_calls" => p["tool_calls"] + 1,
              "last_activity" => "tool: " <> tool_name(event)
          }

        :text ->
          %{p | "last_activity" => "writing"}

        :thinking ->
          %{p | "last_activity" => "thinking"}

        _ ->
          p
      end

    %{job | "progress" => p}
  end

  defp tool_name(%{data: data}) when is_map(data),
    do:
      to_string(data[:name] || data["name"] || data[:tool] || data["tool"] || data["type"] || "?")

  defp tool_name(_), do: "?"

  defp settle(s, ref, status, result, error) do
    case Map.pop(s.refs, ref) do
      {nil, _} -> s
      {id, refs} -> %{s | refs: refs} |> complete(id, status, result, error) |> dispatch_pending()
    end
  end

  defp claims_id(nil), do: nil
  defp claims_id(writer), do: :ets.whereis(Writer.claims(writer))

  # Only the writer's notification can release a job to dispatch. A cancel
  # can settle an already readable row while its outcome write is still out.
  defp promote(s, id) do
    case s.accepting[id] do
      %{task_stop: _} = entry ->
        s = %{s | accepting: Map.delete(s.accepting, id), pending: s.pending ++ [id]}
        s = put_in(s.task_stop_holds[id], entry)
        record_submission(s, id, entry.job)

      _ ->
        dispatch_accepted(s, id)
    end
  end

  defp release_held_job(s, id, entry, cancel?) do
    case row(s, id) do
      [{_, %{"status" => "queued"}, _}] when cancel? ->
        %{s | pending: List.delete(s.pending, id)}
        |> complete(id, "cancelled", nil, :cancelled)
        |> dispatch_pending()

      _ ->
        notify_retry_decided(s, entry.priv, id)
        dispatch_pending(s)
    end
  end

  defp dispatch_accepted(s, id) do
    {entry, accepting} = Map.pop(s.accepting, id)
    s = %{s | accepting: accepting}

    case {entry, row(s, id)} do
      {%{} = entry, [{_, %{"status" => status}, _}]} when status not in @terminal ->
        if entry[:cancel_before_dispatch] do
          s |> record_submission(id, entry.job) |> complete(id, "cancelled", nil, :cancelled)
        else
          accept(s, id, entry.job, entry.priv)
        end

      _ ->
        s
    end
  end

  # An acknowledged acceptance: the job enters the table (the writer may
  # have put it there already) and the queue.
  defp accept(s, id, job, priv) do
    :ets.insert(s.table, {id, job, priv})
    notify_retry_decided(s, priv, id)
    s = record_submission(s, id, job)
    dispatch_pending(%{s | pending: s.pending ++ [id]})
  end

  defp notify_retry_decided(s, %{task_retry?: true, task_id: task_id}, id) do
    if pid = Process.whereis(s.tasks), do: send(pid, {:task_retry_decided, task_id, id})
  end

  defp notify_retry_decided(_s, _priv, _id), do: :ok

  defp record_submission(s, id, job) do
    emit(:submitted, job, %{system_time: System.system_time()})
    record_change(s, id, "queued")
  end

  # Terminal bookkeeping shared by dispatched and never-dispatched jobs.
  # Callers run dispatch_pending/1 afterwards when a slot may have freed.
  # The slot frees now; the outcome is announced (feed, tasks, waiters,
  # cancellers) once its write is acknowledged.
  defp complete(s, id, status, result, error) do
    {job, priv, written?} = finish(s, id, status, result, error)

    if s.writer && priv.ref && !priv.target_ephemeral,
      do: GenServer.cast(s.manager, {:settled, self(), id})

    if priv.mon, do: Process.demonitor(priv.mon, [:flush])

    if job["ephemeral"] do
      inc = priv.incarnation
      spawn(fn -> GenServer.call(s.manager, {:agent_dispose, job["agent"], inc}) end)
    end

    # The global and backend slots free now. An agent that ran the job stays
    # busy until the outcome is announced, so it runs one job at a time as
    # readers see it.
    held = Map.has_key?(s.inflight, id)
    s = %{s | monitors: Map.delete(s.monitors, priv.mon), inflight: Map.delete(s.inflight, id)}

    if written? do
      # Announced anyway at the deadline: the outcome stands, and a failed
      # write shows in the store health.
      timer = Process.send_after(self(), {:settle_deadline, id}, s.store_timeout)
      %{s | settling: Map.put(s.settling, id, {timer, job, priv, held})}
    else
      s = announce_now(s, id)
      if held, do: %{s | busy: MapSet.delete(s.busy, job["agent"])}, else: s
    end
  end

  # Tell everyone the job ended: the change feed, tasks, waiters, cancellers.
  # Settlements are written in order, so they are announced in order too.
  defp announce(s, id) do
    case Map.pop(s.settling, id) do
      {{timer, job, priv, held}, settling} ->
        Process.cancel_timer(timer)
        :ets.insert(s.table, {id, job, priv})
        s = announce_now(%{s | settling: settling}, id)
        # The agent takes its next job only once this outcome is out.
        if held, do: dispatch_pending(%{s | busy: MapSet.delete(s.busy, job["agent"])}), else: s

      {nil, _} ->
        s
    end
  end

  defp announce_now(s, id) do
    case :ets.lookup(s.table, id) do
      [{_, job, priv}] ->
        s = record_change(s, id, job["status"])
        # Before the waiters, so a caller that saw the job end finds its task moved.
        notify_tasks(s, job, priv)
        s = settle_waiters(s, id)

        {cancellers, cancelling} = Map.pop(s.cancelling, id, [])
        Enum.each(cancellers, &GenServer.reply(&1, {:ok, job}))
        %{s | cancelling: cancelling}

      # Evicted before its write came back: nothing left to announce.
      [] ->
        s
    end
  end

  defp add_waiter(s, ids, pending, mode, timeout, {pid, _tag} = from) do
    monitor = Process.monitor(pid)
    timer = Process.send_after(self(), {:await_timeout, monitor}, timeout)
    waiter = %{from: from, timer: timer, ids: ids, pending: MapSet.new(pending), mode: mode}

    waiters =
      Enum.reduce(ids, s.waiters, fn id, waiters ->
        Map.update(waiters, id, MapSet.new([monitor]), &MapSet.put(&1, monitor))
      end)

    %{s | waiters: waiters, waiter_jobs: Map.put(s.waiter_jobs, monitor, waiter)}
  end

  defp settle_waiters(s, id) do
    Enum.reduce(Map.get(s.waiters, id, []), s, fn monitor, s ->
      waiter = Map.fetch!(s.waiter_jobs, monitor)
      pending = MapSet.delete(waiter.pending, id)

      if waiter.mode == :all and MapSet.size(pending) > 0 do
        put_in(s.waiter_jobs[monitor].pending, pending)
      else
        {waiter, s} = remove_waiter(s, monitor)
        GenServer.reply(waiter.from, waiter_reply(s, waiter))
        s
      end
    end)
  end

  defp expire_waiters(s, id) do
    Enum.reduce(Map.get(s.waiters, id, []), s, fn monitor, s ->
      {waiter, s} = remove_waiter(s, monitor)
      GenServer.reply(waiter.from, {:error, {:unknown_job, id}})
      s
    end)
  end

  defp waiter_reply(s, %{mode: :single, ids: [id]}), do: {:ok, lookup(s, id)}
  defp waiter_reply(s, %{ids: ids}), do: snapshots(s, ids)

  defp snapshots(s, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, jobs} ->
      case lookup(s, id) do
        nil -> {:halt, {:error, {:unknown_job, id}}}
        job -> {:cont, {:ok, [job | jobs]}}
      end
    end)
    |> case do
      {:ok, jobs} -> {:ok, Enum.reverse(jobs)}
      error -> error
    end
  end

  defp remove_waiter(s, monitor) do
    case Map.pop(s.waiter_jobs, monitor) do
      {nil, _} ->
        {nil, s}

      {waiter, waiter_jobs} ->
        Process.cancel_timer(waiter.timer)
        Process.demonitor(monitor, [:flush])

        waiters =
          Enum.reduce(waiter.ids, s.waiters, fn id, waiters ->
            remaining = waiters |> Map.fetch!(id) |> MapSet.delete(monitor)

            if MapSet.size(remaining) == 0,
              do: Map.delete(waiters, id),
              else: Map.put(waiters, id, remaining)
          end)

        {waiter, %{s | waiters: waiters, waiter_jobs: waiter_jobs}}
    end
  end

  # A job's row as everyone will see it: a settled job whose outcome write is
  # out is read with its outcome, for decisions inside this process.
  defp row(s, id) do
    case s.settling do
      %{^id => {_, job, priv, _}} -> [{id, job, priv}]
      _ -> :ets.lookup(s.table, id)
    end
  end

  # Whether the plain runner may act on a job. Under :reachable (default), as
  # GenAgentServer.job_hidden_from_runners?/2: the runner token's own jobs,
  # or a job on the current launch of an agent it reaches now. Under :all, a
  # live agent the runner cannot reach hides its jobs, finished or not; an
  # agent that is gone (a finished run) has nothing left to protect, but a
  # task's jobs are only as visible as the task.
  defp runner_reaches?(:reachable, target, _st, priv) do
    cond do
      priv[:created_by] == :runner and is_nil(priv[:principal]) and not priv.task ->
        true

      is_nil(target) ->
        false

      true ->
        target.runner_access == true and is_binary(priv.incarnation) and
          priv.incarnation == target.incarnation
    end
  end

  defp runner_reaches?(:all, nil, st, priv), do: st in @terminal and not priv.task

  defp runner_reaches?(:all, target, _st, priv),
    do: target.runner_access == true and same_task_agent?(priv, target)

  defp add_canceller(s, id, from),
    do: %{s | cancelling: Map.update(s.cancelling, id, [from], &[from | &1])}

  # The outcome travels with the notification: the job may be evicted before
  # the task process reads it. Like the job store, not told about the failures
  # a VM shutdown produces.
  defp notify_tasks(%{tasks: nil}, _job, _priv), do: :ok

  defp notify_tasks(s, %{"status" => status} = job, priv) do
    pid = Process.whereis(s.tasks)
    signal = if priv[:task_retry?], do: :task_retry_finished, else: :task_job_finished

    if pid && (status == "completed" or not s.vm_stopping?.()),
      do: send(pid, {signal, job, priv.error_code})

    :ok
  end

  defp replaced?(nil, _target), do: false
  defp replaced?(looked_up, target), do: looked_up.incarnation != target.incarnation

  defp same_task_agent?(%{task: true} = priv, target),
    do: priv.incarnation == target.incarnation

  defp same_task_agent?(_priv, _target), do: true

  # Lineage of a job created by delegation: `meta[:parent_job]` names the
  # running job it was created from. The parent must be running (delegation
  # happens inside a turn) and, for a runner, on an agent the runner can reach.
  # A parent the caller may not see fails exactly like an unknown one.
  # A scoped principal bound to a session agent delegates from that agent's
  # running job, whatever it states.
  defp lineage(s, %{scope: %Scope{session_agent: bound}} = meta) when is_binary(bound) do
    case {session_job(s, bound), meta[:parent_job]} do
      {nil, _} -> stated_lineage(s, meta)
      {job_id, stated} when stated in [nil, job_id] -> parent_lineage(s, job_id)
      {_job_id, _other} -> {:error, {:invalid_parent_job, :not_session_job}}
    end
  end

  defp lineage(s, meta), do: stated_lineage(s, meta)

  defp stated_lineage(_s, %{parent_job: nil}),
    do: {:ok, %{parent_job: nil, root_job: nil, depth: 0}}

  defp stated_lineage(s, %{parent_job: parent} = meta) when is_binary(parent) do
    with [{_, job, priv}] <- row(s, parent),
         true <- parent_visible?(s, job, priv, meta),
         "running" <- job["status"] do
      parent_lineage(s, parent, job, priv)
    else
      status when is_binary(status) -> {:error, {:invalid_parent_job, :not_running}}
      _ -> {:error, {:invalid_parent_job, :unknown}}
    end
  end

  defp stated_lineage(_s, %{parent_job: _}), do: {:error, {:invalid_parent_job, :unknown}}
  defp stated_lineage(_s, _meta), do: {:ok, %{parent_job: nil, root_job: nil, depth: 0}}

  # The job the bound session agent is running now (agents run one of our
  # jobs at a time).
  defp session_job(s, agent) do
    Enum.find_value(s.inflight, fn {id, _backend} ->
      case :ets.lookup(s.table, id) do
        [{_, %{"agent" => ^agent, "status" => "running"}, _}] -> id
        _ -> nil
      end
    end)
  end

  defp parent_lineage(s, parent) do
    [{_, job, priv}] = :ets.lookup(s.table, parent)
    parent_lineage(s, parent, job, priv)
  end

  defp parent_lineage(s, parent, job, priv) do
    depth = (job["depth"] || 0) + 1
    children = Map.get(priv, :children, 0)

    cond do
      s.max_depth != nil and depth > s.max_depth ->
        {:error, {:delegation_limit, :depth, s.max_depth}}

      s.max_children != nil and children >= s.max_children ->
        {:error, {:delegation_limit, :children, s.max_children}}

      true ->
        {:ok, %{parent_job: parent, root_job: job["root_job"] || parent, depth: depth}}
    end
  end

  defp parent_visible?(s, job, priv, meta) do
    target = s.targets[job["agent"]]

    case meta do
      # A scoped principal names its own jobs, or jobs on agents it reaches.
      %{scope: %Scope{} = scope} ->
        priv[:principal] == scope.name or
          (target != nil and Scope.reaches?(scope, job["agent"], target) and
             same_task_agent?(priv, target))

      %{actor: :runner} ->
        target != nil and target.runner_access == true and same_task_agent?(priv, target)

      _ ->
        true
    end
  end

  defp cancel_in_agent(pid, ref) do
    case safe(fn -> Client.cancel_request(pid, ref) end) do
      {:error, :current} -> {:interrupt, safe(fn -> Client.interrupt_request(pid, ref) end)}
      other -> other
    end
  end

  # At most 12 s, well inside the facade's 15 s call into Jobs (leaving room
  # for a busy mailbox and the reply), so a refusal arrives as
  # job_store_unavailable rather than an exit.
  defp store_timeout!(opts) do
    case Keyword.get(opts, :job_store_timeout_ms, 10_000) do
      ms when is_integer(ms) and ms > 0 and ms <= 12_000 ->
        ms

      other ->
        raise ArgumentError, "job_store_timeout_ms must be 1..12000, got: #{inspect(other)}"
    end
  end

  defp uncount_child(s, %{parent_job: nil}), do: s

  defp uncount_child(s, %{parent_job: parent}) do
    case :ets.lookup(s.table, parent) do
      [{_, job, priv}] ->
        :ets.insert(s.table, {parent, job, Map.update(priv, :children, 0, &max(&1 - 1, 0))})

      [] ->
        :ok
    end

    s
  end

  defp count_child(s, %{parent_job: nil}), do: s

  defp count_child(s, %{parent_job: parent}) do
    [{_, job, priv}] = :ets.lookup(s.table, parent)
    :ets.insert(s.table, {parent, job, Map.update(priv, :children, 1, &(&1 + 1))})
    s
  end

  # Walk the queue in FIFO order, dispatching every job whose agent is free
  # and whose backend and the global limit have room. Jobs that cannot go yet
  # keep their place.
  # One clause per dispatch outcome; splitting it would scatter the order.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp dispatch_pending(s) do
    # A close holds the incarnation even before its job is admitted. As we
    # walk the queue, any other earlier waiting job also holds its own agent.
    held =
      Enum.reduce(s.closing_agents, MapSet.new(), fn {_id, hold}, held ->
        %{agent: agent, incarnation: incarnation} = hold
        hold_job_agent(held, agent, s.targets[agent], incarnation)
      end)

    {s, keep, _held} =
      Enum.reduce(s.pending, {s, [], held}, fn id, {s, keep, held} ->
        case {s.task_stop_holds[id], row(s, id)} do
          {%{job: %{"agent" => agent}, priv: %{incarnation: incarnation}}, _} ->
            {s, [id | keep], hold_job_agent(held, agent, s.targets[agent], incarnation)}

          {nil, [{_, %{"status" => "queued", "agent" => agent}, priv}]} ->
            t = s.targets[agent]

            cond do
              is_nil(t) or t.incarnation != priv.incarnation ->
                {complete(s, id, "failed", nil, {:agent_gone, agent}), keep, held}

              is_nil(t.pid) ->
                {complete(s, id, "failed", nil, {:agent_not_running, agent}), keep, held}

              # Queued by a runner, but the agent is no longer runner-reachable.
              priv[:created_by] == :runner and not runner_valid?(priv, agent, t) ->
                {complete(s, id, "failed", nil, :not_permitted), keep, held}

              MapSet.member?(held, agent) or MapSet.member?(s.busy, agent) or
                not is_pid(t.pid) or not Process.alive?(t.pid) or
                not room?(s.limit, map_size(s.inflight)) or
                  not room?(s.backend_limits[t.backend], backend_load(s, t.backend)) ->
                {s, [id | keep], MapSet.put(held, agent)}

              true ->
                {dispatch(s, id, agent, t), keep, held}
            end

          _gone_or_terminal ->
            {s, keep, held}
        end
      end)

    %{s | pending: Enum.reverse(keep)}
  end

  defp hold_job_agent(held, agent, %{incarnation: incarnation}, incarnation),
    do: MapSet.put(held, agent)

  defp hold_job_agent(held, _agent, _target, _incarnation), do: held

  # Pushes and caller lookups can arrive out of order; the manager's sequence
  # number decides which is newer.
  defp apply_target(s, n, t) do
    # A dead pid in a lookup means the manager's own news is on its way or
    # already applied; installing it could strand jobs as :restarting.
    dead? = is_pid(t.pid) and not Process.alive?(t.pid)

    if newer?(s, n, t.seq) and not dead? do
      s = put_target(%{s | tombstones: Map.delete(s.tombstones, n)}, n, t)
      revoke_runner_jobs(s, n, t)
    else
      s
    end
  end

  # Revoking runner access fails the agent's queued runner-created jobs
  # instead of letting them run on the new definition.
  # A runner job stays valid only while the agent is runner-reachable and
  # still on the definition revision it was admitted under.
  defp runner_valid?(priv, n, t),
    do:
      t.runner_access == true and priv[:revision] == t[:revision] and
        (is_nil(priv[:scope]) or Scope.reaches?(priv.scope, n, t))

  defp revoke_runner_jobs(s, n, t) do
    {revoked, keep} =
      Enum.split_with(s.pending, fn id ->
        case :ets.lookup(s.table, id) do
          [{_, %{"agent" => ^n, "status" => "queued"}, %{created_by: :runner} = priv}] ->
            not runner_valid?(priv, n, t)

          _ ->
            false
        end
      end)

    Enum.reduce(revoked, %{s | pending: keep}, fn id, s ->
      complete(s, id, "failed", nil, :not_permitted)
    end)
  end

  defp newer?(s, n, seq) do
    known =
      case {s.targets[n], s.tombstones[n]} do
        {%{seq: k}, _} -> k
        {nil, {k, _}} -> k
        _ -> -1
      end

    seq >= known
  end

  defp put_target(s, n, nil), do: %{s | targets: Map.delete(s.targets, n)}

  defp put_target(s, n, t) do
    # Watch each new pid so a dead agent stops taking jobs at once.
    mons =
      if is_pid(t.pid) and t.pid != get_in(s.targets, [n, :pid]),
        do: Map.put(s.target_mons, Process.monitor(t.pid), n),
        else: s.target_mons

    %{s | targets: Map.put(s.targets, n, t), target_mons: mons}
  end

  defp room?(nil, _load), do: true
  defp room?(:infinity, _load), do: true
  defp room?(limit, load), do: load < limit

  defp backend_load(s, backend), do: Enum.count(s.inflight, fn {_, b} -> b == backend end)

  defp dispatch(s, id, agent, %{pid: pid, backend: backend}) do
    [{_, job, priv}] = :ets.lookup(s.table, id)
    mon = Process.monitor(pid)
    dispatched = System.monotonic_time()
    # Persist the dispatch timestamp even for a job accepted on an earlier turn.
    job = %{job | "status" => "running", "started_at" => now(), "backend" => backend}
    Writer.put(s.writer, job, priv)
    {:submitted, ref} = Client.submit_with_completion(pid, priv.prompt, self(), stream_to: self())

    if s.writer && !priv.target_ephemeral,
      do: GenServer.cast(s.manager, {:dispatched, self(), id, pid, ref})

    # The job runs on the backend the agent was launched with, which an update
    # since submission may have changed. The prompt is no longer needed.
    priv = %{priv | ref: ref, pid: pid, mon: mon, prompt: nil, dispatched: dispatched}
    :ets.insert(s.table, {id, job, priv})
    emit(:started, job, %{duration_ms: elapsed_ms(priv.submitted)})
    s = record_change(s, id, "running")

    %{
      s
      | refs: Map.put(s.refs, ref, id),
        monitors: Map.put(s.monitors, mon, id),
        inflight: Map.put(s.inflight, id, backend),
        busy: MapSet.put(s.busy, agent)
    }
  end

  # Records a settlement (store and usage) unless the VM is stopping and the
  # job did not complete. True when its write is out to the store.
  defp settle_record(s, id, job, priv) do
    skip? = not is_nil(s.writer) and job["status"] != "completed" and s.vm_stopping?.()
    written? = not skip? and not is_nil(s.writer)

    unless skip? do
      if written?, do: Writer.put_ack(s.writer, job, priv, self(), {:settle, id})
      :ok = Usage.record(s.usage, job, if(priv.task, do: priv.incarnation))
    end

    written?
  end

  defp finish(s, id, status, result, error) do
    [{_, job, priv}] = :ets.lookup(s.table, id)

    usage = get_in(result, ["usage"]) || priv.usage

    cost = priv.cost_usd || cost_usd(usage)

    result =
      if result do
        result = Map.put(result, "usage", usage)
        if cost, do: Map.put(result, "cost_usd", cost), else: result
      end

    job = %{
      job
      | "status" => status,
        "result" => result,
        "usage" => usage,
        "cost_usd" => cost,
        "finished_at" => now(),
        "error" => error && GenAgentServer.PublicError.describe(error),
        "error_info" => GenAgentServer.PublicError.info(error)
    }

    measurements =
      for field <- [:input_tokens, :output_tokens],
          value = get_in(usage, [Atom.to_string(field)]),
          is_number(value),
          into: %{duration_ms: elapsed_ms(priv.submitted)},
          do: {field, value}

    measurements = if cost, do: Map.put(measurements, :cost_usd, cost), else: measurements

    priv = Map.put(%{priv | prompt: nil}, :error_code, error_code(status, error))
    # VM shutdown can stop agents before Jobs, producing synthetic failures
    # for both active and pending work. Leave those records unsettled.
    # Settlement is an acknowledged write, handed to the writer; complete/5
    # announces the outcome once it is written. A failed write is reported by
    # the store health; the outcome stands.
    written? = settle_record(s, id, job, priv)

    # A written outcome enters the table when its write is acknowledged
    # (announce/2): until then readers see the job as it was.
    unless written?, do: :ets.insert(s.table, {id, job, priv})
    emit(:finished, job, measurements)
    {job, priv, written?}
  end

  # A server-defined code for a failed job, safe to show a runner: derived
  # from the shape of the reason, never from backend text.
  defp error_code(_status, nil), do: nil
  defp error_code("cancelled", _), do: "cancelled"
  defp error_code("interrupted", _), do: "interrupted"
  defp error_code(_, :cancelled), do: "cancelled"
  defp error_code(_, :interrupted), do: "interrupted"
  defp error_code(_, :not_permitted), do: "not_permitted"
  defp error_code(_, :cwd_missing), do: "cwd_missing"

  defp error_code(_, {tag, _}) when tag in [:agent_gone, :agent_not_running, :agent_down],
    do: "agent_unavailable"

  defp error_code(_, {:rejected, _}), do: "rejected"
  defp error_code(_, %GenAgent.Backend.Error{kind: :session_not_found}), do: "session_not_found"

  defp error_code(_, reason) do
    tag =
      case reason do
        a when is_atom(a) ->
          Atom.to_string(a)

        t when is_tuple(t) and tuple_size(t) > 0 and is_atom(elem(t, 0)) ->
          Atom.to_string(elem(t, 0))

        _ ->
          ""
      end

    cond do
      tag =~ "watchdog" -> "watchdog"
      tag =~ "timeout" -> "timeout"
      tag in ["invalid_option", "unknown_option", "invalid_options"] -> "invalid_options"
      true -> "backend_error"
    end
  end

  defp emit(event, job, measurements) do
    :telemetry.execute([:gen_agent_server, :job, event], measurements, %{
      job_id: job["id"],
      agent: job["agent"],
      persona: job["persona"],
      backend: job["backend"],
      status: job["status"],
      ephemeral: job["ephemeral"]
    })
  end

  defp elapsed_ms(start, stop \\ System.monotonic_time()),
    do: System.convert_time_unit(stop - start, :native, :millisecond)

  defp safe(fun) do
    fun.()
  catch
    :exit, reason -> {:exit, reason}
  end

  defp jsonable(nil), do: nil
  defp jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()

  defp jsonable(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), jsonable(v)} end)

  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(v) when is_atom(v) and not is_boolean(v), do: to_string(v)
  defp jsonable(v), do: v

  defp preview(p) when byte_size(p) > 200 do
    prefix =
      case :unicode.characters_to_binary(binary_part(p, 0, 200)) do
        valid when is_binary(valid) -> valid
        {_, valid, _rest} -> valid
      end

    prefix <> "…"
  end

  defp preview(p), do: p

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp now_ms, do: System.system_time(:millisecond)
  defp to_ms(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)
end
