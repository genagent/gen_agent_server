defmodule GenAgentServer.Tasks do
  @moduledoc false
  # Task records beside jobs (experimental). The only writer of the task store,
  # so every change is serialized and each record is saved with its events.
  #
  # A task's latest job drives it: Jobs sends the finished job and its outcome
  # is applied once ("settled_job"). It is also applied before any operation
  # that reads or changes the task, so none acts on a stale state, and before
  # "job_id" is replaced, so none is lost.
  # A state the worker chose during a job (anything but "working") survives that
  # job completing; a job that does not complete always stops the task.
  #
  # A task belongs to the agent launch it created, its name and "incarnation":
  # a later agent of the same name is not the task's agent.
  #
  # The record is saved before the agent is started. One found on boot with no
  # job was cut short: it takes over the job accepted for it, if any, and is
  # stopped as "start interrupted" otherwise. Nothing is started again.
  use GenServer
  require Logger

  alias GenAgentServer.{JobView, Manager}

  @closed ~w(done dropped)
  @states ~w(not_started working needs_input ready_for_review stopped) ++ @closed
  @worker_states ~w(working needs_input ready_for_review stopped)
  @priorities ~w(normal important can_wait)
  @terminal ~w(completed failed cancelled interrupted lost)

  @title_bytes 200
  @label_bytes 64
  @key_bytes 200
  @report_bytes 4096
  @report_key_bytes 24
  @redacted_key "[redacted]"
  @report_key_run ~r/[A-Za-z0-9_-]{#{@report_key_bytes},}/
  # Allow for the largest possible shrinkage from redaction and one key of lookahead.
  @report_scan_bytes div(@report_bytes * @report_key_bytes, byte_size(@redacted_key)) +
                       @report_key_bytes
  @question_bytes 1024
  @max_options 8
  @option_bytes 200
  @max_outputs 20
  @url_bytes 2048
  @max_tags 16
  @snapshot_limit 200
  @retry_outcome_delay_ms 1_000
  @retirement_retry_ms 1_000

  # The worker's report key is stored only as `report_key_hash`; the key
  # itself lives only in the call that submits the prompt carrying it.
  # `key_job` is that prompt's job. Neither is ever returned.
  # `key_delivered` records, when `key_job` settles, whether it started.
  @private ~w(
    report_job settled_job idempotency_hash incarnation report_key_hash key_job key_delivered
    pending_retry_job
  )
  # Free text a runner does not get back, as with admin job results.
  @content ~w(last_report question options outputs idempotency_key close_note)
  @row ~w(id title state owner tags priority updated_at)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  # Runs in the caller: only plain data reaches this process, where an encoder
  # or a `length/1` could not handle anything else.
  def input(given) do
    Enum.reduce_while(given, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if plain?(value) do
        {:cont, {:ok, Map.put(acc, Atom.to_string(key), stringify(value))}}
      else
        message =
          "#{key} must be plain data: UTF-8 strings, numbers, booleans, atoms, lists and maps"

        {:halt, invalid(message)}
      end
    end)
  end

  defp plain?(value) when is_binary(value), do: String.valid?(value)
  defp plain?(value) when is_atom(value) or is_number(value), do: true
  defp plain?([]), do: true
  defp plain?([head | tail]), do: is_list(tail) and plain?(head) and plain?(tail)
  defp plain?(%_{}), do: false

  defp plain?(%{} = map),
    do: Enum.all?(map, fn {k, v} -> (is_atom(k) or is_binary(k)) and plain?(k) and plain?(v) end)

  defp plain?(_), do: false

  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {mod, args} = Keyword.fetch!(opts, :store)
    store_ref = opts[:store_ref]
    opened = if store_ref, do: {:ok, store_ref}, else: mod.init(args)

    case opened do
      {:ok, ref} ->
        s = %{
          mod: mod,
          ref: ref,
          owns_store?: is_nil(store_ref),
          server: Keyword.fetch!(opts, :server),
          report_tool: Keyword.fetch!(opts, :report_tool),
          retry_outcomes: %{},
          retry_lookups: %{},
          close_workers: %{}
        }

        open_agents = recover_open_tasks(s)
        GenAgentServer.Jobs.recover_task_stops(Module.concat(s.server, Jobs))
        GenServer.cast(manager(s), {:task_agent_incarnations, self(), open_agents})
        {:ok, s}

      {:error, reason} ->
        {:stop, {:task_store_init_failed, reason}}
    end
  end

  @impl true
  def terminate(_reason, %{owns_store?: true} = s), do: s.mod.close(s.ref)
  def terminate(_reason, _s), do: :ok

  @impl true
  def handle_info({:task_job_finished, job, code}, s) do
    with {:ok, tasks} <- s.mod.list(s.ref, %{job_id: job["id"]}) do
      Enum.each(tasks, &settle(s, &1, {job, code}))
    end

    {:noreply, s}
  end

  def handle_info(
        {:task_retry_finished, %{"id" => id, "label" => label, "agent" => agent} = job, code},
        s
      ) do
    job =
      job
      |> Map.take(~w(id label agent status started_at))
      |> Map.put("result", %{
        "text" => bounded(get_in(job, ["result", "text"]), @report_scan_bytes)
      })

    retry = %{
      label: label,
      agent: agent,
      outcome: fn task -> {retry_outcome_job(task, job), code} end
    }

    {:noreply, store_retry_outcome(s, id, retry)}
  end

  def handle_info({:retry_finished_job, id}, s) do
    case Map.pop(s.retry_outcomes, id) do
      {%{} = retry, keep} ->
        {:noreply, store_retry_outcome(%{s | retry_outcomes: keep}, id, retry)}

      {nil, _keep} ->
        {:noreply, s}
    end
  end

  def handle_info({:retry_previous_job, id, outcome}, s) do
    case s.retry_outcomes[id] do
      %{previous?: true} -> {:noreply, s}
      nil -> {:noreply, store_retry_outcome(s, id, outcome)}
      _retry_outcome -> {:noreply, s}
    end
  end

  def handle_info({:task_retry_decided, task_id, retry}, s),
    do: {:noreply, queue_retry_lookup(s, task_id, retry, 0)}

  def handle_info({:start_retry_lookup, task_id, retry, token} = message, s) do
    if s.retry_lookups[retry] == token do
      case Process.whereis(Module.concat(s.server, Jobs)) do
        nil -> Process.send_after(self(), message, @retry_outcome_delay_ms)
        jobs -> GenAgentServer.Jobs.lookup_task_retry(jobs, retry, task_id, token)
      end
    end

    {:noreply, s}
  end

  def handle_info({:task_retry_lookup, task_id, retry, token, status}, s) do
    if s.retry_lookups[retry] == token do
      s = %{s | retry_lookups: Map.delete(s.retry_lookups, retry)}

      result =
        with {:ok, %{"pending_retry_job" => ^retry} = task} <- s.mod.get(s.ref, task_id),
             {:ok, task} <- reconcile_retry(s, task, retry, fn -> status end) do
          recover(s, task, job(s, task["job_id"]))
        end

      s =
        if match?({:error, _}, result),
          do: queue_retry_lookup(s, task_id, retry, @retry_outcome_delay_ms),
          else: s

      {:noreply, s}
    else
      {:noreply, s}
    end
  end

  def handle_info({:recover_task_stop, task_id, id, kind, token} = message, s) do
    jobs = Module.concat(s.server, Jobs)

    # A committed stop or close clears a retry marker and settles the current job.
    case s.mod.get(s.ref, task_id) do
      {:ok, %{"pending_retry_job" => ^id}} when kind == :retry ->
        GenAgentServer.Jobs.finish_task_stop(jobs, id, token, false)

      {:ok, task} ->
        cancel? = kind == :retry or obsolete_task_job?(task, id)
        GenAgentServer.Jobs.finish_task_stop(jobs, id, token, cancel?)

      {:error, _} ->
        Process.send_after(self(), message, @retry_outcome_delay_ms)
    end

    {:noreply, s}
  end

  def handle_info({:recover_task_close, id, _token, _ack}, s)
      when is_map_key(s.close_workers, id),
      do: {:noreply, s}

  def handle_info({:recover_task_close, id, token, ack} = message, s) do
    case s.mod.get(s.ref, id) do
      {:ok, %{"state" => state} = task} when state in @closed ->
        {:noreply, start_close_worker(s, task, token, :running_only, ack)}

      {:ok, _} ->
        finish_task_close(s, id, token)
        {:noreply, s}

      {:error, _} ->
        Process.send_after(self(), message, @retry_outcome_delay_ms)
        {:noreply, s}
    end
  end

  def handle_info({:task_close_finished, id, pid, result}, s) do
    case s.close_workers do
      %{^id => %{pid: ^pid, monitor: monitor} = worker} ->
        Process.demonitor(monitor, [:flush])
        {:noreply, finish_close_worker(s, id, worker, result)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({{:task_close_worker, id}, monitor, :process, pid, _reason}, s) do
    case s.close_workers do
      %{^id => %{pid: ^pid, monitor: ^monitor} = worker} ->
        {:noreply, finish_close_worker(s, id, worker, :worker_exit)}

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:task_agent_incarnations, incarnations}, s) do
    # Task and agent names share a suffix. Look up only currently registered
    # agents so recovery never has to scan the history of closed tasks.
    for {<<"task-", suffix::binary>> = agent, incarnation} <- incarnations,
        is_binary(incarnation) do
      send(self(), {:recover_closed_agent, "task_" <> suffix, agent, incarnation})
    end

    {:noreply, s}
  end

  def handle_info({:recover_closed_agent, id, agent, incarnation} = message, s) do
    case s.mod.get(s.ref, id) do
      {:ok, %{"state" => state, "agent" => ^agent, "incarnation" => ^incarnation}}
      when state in @closed ->
        jobs = Module.concat(s.server, Jobs)
        GenAgentServer.Jobs.retire_closed_task_agent(jobs, id, agent, incarnation)

      {:ok, _} ->
        GenServer.cast(manager(s), {:restore_task_agent, self(), agent, incarnation})

      {:error, _} ->
        Process.send_after(self(), message, @retirement_retry_ms)
    end

    {:noreply, s}
  end

  def handle_info(_message, s), do: {:noreply, s}

  @impl true
  def handle_call({:start, attrs}, _from, s), do: {:reply, start_task(s, attrs), s}

  def handle_call({:get, id, role}, _from, s) do
    reply =
      with {:ok, task} <- fetch(s, id, role),
           {:ok, events} <- s.mod.events(s.ref, id, 10) do
        extra = %{"job" => job_summary(s, task, role), "events" => events}
        {:ok, Map.merge(public(s, task, role), extra)}
      end

    {:reply, reply, s}
  end

  def handle_call({:list, attrs, role}, _from, s), do: {:reply, list_tasks(s, attrs, role), s}

  # `sessions`: the calling agent, when known (from the caller and from its
  # scope); only the task of that agent may be updated.
  #
  # The caller's reach is read once, at the start, like a job read: an agent
  # relabelled out of the scope while the update runs does not stop it.
  # `lookups` were read by the caller before its request waited here
  # (update_lookups/3), which is the "read once, at the start" of an update.
  def handle_call({:update, id, attrs, role, sessions, {_, _, table} = lookups}, _from, s) do
    key = attrs["report_key_hash"]

    reply =
      with {:ok, task, reach} <- fetch_own(s, id, role, sessions, key, lookups),
           :ok <- open(task),
           {:ok, new} <- apply_update(s, task, attrs),
           # Settlement can wait on the store while the agent is retired.
           :ok <- current_launch(task, table),
           {:ok, new} <- save(s, task, new) do
        {:ok, own_public(s, new, role, sessions, reach)}
      end

    {:reply, reply, s}
  end

  def handle_call({:message, id, text, from, expected}, _from, s),
    do: {:reply, message(s, id, text, from, expected), s}

  def handle_call({:stop, id, reason}, _from, s), do: {:reply, stop(s, id, reason), s}

  def handle_call({:close, id, outcome, note, ack}, _from, s) do
    case close(s, id, outcome, note, ack) do
      {:closing, reply, s} -> {:reply, {:closing, reply}, s}
      error -> {:reply, error, s}
    end
  end

  def handle_call({:changes, attrs}, _from, s), do: {:reply, changes(s, attrs), s}

  # ----------------------------------------------------------------- start

  defp start_task(s, attrs) do
    with {:ok, spec} <- start_spec(attrs),
         :new <- existing(s, spec),
         :ok <- parent(s, spec.fields["parent_id"]) do
      launch(s, spec)
    else
      {:existing, task} ->
        existing_start(s, task)

      error ->
        error
    end
  end

  defp existing_start(s, %{"pending_retry_job" => retry, "job_id" => current} = task)
       when retry != current do
    case reconcile_retry(s, task, retry, fn -> :accepting end) do
      {:ok, task} ->
        {:ok, public(s, settle(s, task), :admin)}

      :accepting ->
        send(self(), {:task_retry_decided, task["id"], retry})
        {:ok, public(s, task, :admin)}

      {:error, _} = error ->
        error
    end
  end

  defp existing_start(s, task) do
    with {:ok, task} <- resolve_retry(s, task), do: {:ok, public(s, settle(s, task), :admin)}
  end

  defp start_spec(attrs) do
    with {:ok, title} <- text(attrs["title"], "title", @title_bytes),
         {:ok, prompt} <- prompt(attrs["prompt"]),
         {:ok, persona} <- text(attrs["persona"], "persona", @label_bytes),
         {:ok, owner} <- text(attrs["owner"] || "main", "owner", @label_bytes),
         {:ok, tags} <- tags(attrs["tags"] || []),
         {:ok, priority} <- one_of(attrs["priority"] || "normal", "priority", @priorities),
         {:ok, provider} <- optional(attrs["provider"], "provider", @label_bytes),
         {:ok, role} <- optional(attrs["role"], "role", @label_bytes),
         {:ok, parent_id} <- optional(attrs["parent_id"], "parent_id", @label_bytes),
         {:ok, key} <- optional(attrs["idempotency_key"], "idempotency_key", @key_bytes),
         {:ok, options} <- object(attrs["options"] || %{}),
         {:ok, runner_access} <- boolean(attrs["runner_access"] || false, "runner_access"),
         {:ok, labels} <- labels(Map.get(attrs, "labels")) do
      fields = %{
        "labels" => labels,
        "title" => title,
        "persona" => persona,
        "owner" => owner,
        "tags" => tags,
        "priority" => priority,
        "provider" => provider,
        "role" => role,
        "parent_id" => parent_id,
        "idempotency_key" => key
      }

      payload = Map.merge(fields, %{"prompt" => prompt, "options" => options})
      payload = Map.put(payload, "runner_access", runner_access)
      # No labels hashes as before labels existed, so a request repeated
      # across the upgrade still finds its task.
      payload = if labels == %{}, do: Map.delete(payload, "labels"), else: payload

      {:ok,
       %{
         fields: Map.put(fields, "idempotency_hash", key && hash(payload)),
         prompt: prompt,
         options: options,
         runner_access: runner_access
       }}
    end
  end

  # Independent of map ordering, so a repeated request hashes the same.
  defp hash(payload) do
    :sha256 |> :crypto.hash(JSON.encode!(canonical(payload))) |> Base.encode16(case: :lower)
  end

  defp canonical(%{} = map),
    do: map |> Enum.map(fn {k, v} -> [to_string(k), canonical(v)] end) |> Enum.sort()

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value

  defp existing(_s, %{fields: %{"idempotency_key" => nil}}), do: :new

  defp existing(s, %{fields: fields}) do
    case s.mod.list(s.ref, %{idempotency_key: fields["idempotency_key"]}) do
      {:ok, []} ->
        :new

      {:ok, [task]} ->
        if task["idempotency_hash"] == fields["idempotency_hash"],
          do: {:existing, task},
          else: {:error, :idempotency_conflict}

      {:error, reason} ->
        {:error, {:task_store_failed, reason}}
    end
  end

  defp parent(_s, nil), do: :ok

  defp parent(s, id) do
    with {:ok, _} <- fetch(s, id, :admin), do: :ok
  end

  # The record, with its idempotency key, is saved first, so that a repeat of a
  # request cut short finds it. A refused start removes it again. Calls from
  # the new worker queue behind this one.
  defp launch(s, spec) do
    short = random_hex(6)
    key = new_key()
    task = new_task(spec, "task_" <> short, "task-" <> short, key_hash(key))

    with :ok <- write(s, task, []) do
      case begin(s, task, spec, key) do
        {:ok, job_id} ->
          accept(s, task, job_id)

        # Nothing says the agent or the job was not created: keep the record.
        {:error, :server_unavailable} = error ->
          interrupt_start(s, task)
          error

        error ->
          discard(s, task, error)
      end
    end
  end

  defp new_key, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp new_task(spec, id, agent, hash) do
    at = now()

    Map.merge(spec.fields, %{
      "report_key_hash" => hash,
      "key_job" => nil,
      "id" => id,
      "state" => "not_started",
      "agent" => agent,
      "incarnation" => random_hex(6),
      "job_id" => nil,
      "last_report" => nil,
      "question" => nil,
      "options" => [],
      "outputs" => [],
      "created_at" => at,
      "updated_at" => at,
      "closed_at" => nil,
      "outcome" => nil,
      "close_note" => nil,
      "report_job" => nil,
      "settled_job" => nil
    })
  end

  defp begin(s, task, spec, key) do
    with :ok <- start_agent(s, task, spec),
         do:
           submit(
             s,
             task,
             spec.prompt <> worker_note(task["id"], s.report_tool, key),
             spec.prompt
           )
  end

  defp accept(s, task, job_id) do
    new = %{
      task
      | "state" => "working",
        "job_id" => job_id,
        "key_job" => job_id,
        "updated_at" => now()
    }

    case write(s, new, started_events(new)) do
      :ok ->
        {:ok, public(s, new, :admin)}

      error ->
        # The backend may have run the prompt: keep the record and its key.
        cancel(s, job_id)
        interrupt_start(s, task)
        error
    end
  end

  # Returns the stopped task even if it cannot be saved.
  defp interrupt_start(s, task) do
    at = now()
    new = %{task | "state" => "stopped", "updated_at" => at}
    new = %{new | "last_report" => "start interrupted"}
    _ = write(s, new, [created_event(new), event(new, "task.stopped", at)])
    new
  end

  defp discard(s, task, error) do
    stop_agent(s, task)
    with {:error, reason} <- s.mod.delete(s.ref, task["id"]), do: log_write_failure(reason)
    error
  end

  defp started_events(task),
    do: [created_event(task), event(task, "task.working", task["updated_at"])]

  defp created_event(task),
    do: event(%{task | "state" => "not_started"}, "task.created", task["created_at"])

  # The worker cannot report on a task whose id it does not know.
  # A task from before report keys has none: its note names no key.
  defp worker_note(id, tool, key) when is_binary(key),
    do:
      "\n\n[This work is task #{id}. Report questions, blockers and outputs with the " <>
        ~s(#{tool} tool, giving task_id "#{id}" and report_key "#{key}". Keep the ) <>
        "key private: do not repeat it or pass it to other agents.]"

  defp worker_note(id, tool, nil),
    do:
      "\n\n[This work is task #{id}. Report questions, blockers and outputs with the #{tool} tool.]"

  defp start_agent(s, task, spec) do
    opts = [
      persona: spec.fields["persona"],
      options: spec.options,
      runner_access: spec.runner_access,
      labels: spec.fields["labels"],
      incarnation: task["incarnation"],
      server: s.server
    ]

    case call(fn -> GenAgentServer.start_agent(task["agent"], opts) end) do
      {:ok, _} -> :ok
      {:ok, _, _warning} -> :ok
      error -> error
    end
  end

  # Already gone is as good as stopped. Without an incarnation no agent is
  # known to be the task's.
  defp stop_agent(s, %{"incarnation" => inc} = task) when is_binary(inc) do
    opts = [incarnation: inc, server: s.server]
    call(fn -> GenAgentServer.stop_agent(task["agent"], opts) end)
  end

  defp stop_agent(_s, _task), do: :ok

  defp manager(s), do: Module.concat(s.server, "Manager")

  # `:task_id` marks the job as submitted here; recovery trusts nothing else.
  # `preview` is what the job keeps as its prompt preview: the prompt without
  # the closing line, so the key is not in the job store.
  defp submit(s, task, prompt, preview, retry_id \\ nil) do
    opts = [
      preview: preview,
      label: task["id"],
      task_id: task["id"],
      task_retry_id: retry_id,
      incarnation: task["incarnation"],
      server: s.server
    ]

    call(fn -> GenAgentServer.submit(task["agent"], prompt, opts) end)
  end

  # A call that does not answer must not take this process down.
  defp call(fun) do
    fun.()
  catch
    :exit, _ -> {:error, :server_unavailable}
  end

  # ---------------------------------------------------------------- update

  defp apply_update(s, task, attrs) do
    given = Map.take(attrs, ~w(state report question options outputs))
    given = Map.reject(given, fn {_, v} -> is_nil(v) end)

    with :ok <- if(given == %{}, do: invalid("nothing to update"), else: :ok),
         {:ok, changes} <- update_fields(given),
         changes = redact_fields(changes, task),
         :ok <- can_work(s, task, changes["state"]) do
      new = Map.merge(task, changes)

      # A new state without a question answers or abandons the old one.
      new =
        if changes["state"] not in [nil, "needs_input"] and not Map.has_key?(changes, "question"),
          do: clear_question(new),
          else: new

      new =
        if Map.has_key?(changes, "last_report"),
          do: %{new | "report_job" => task["job_id"]},
          else: new

      {:ok, new}
    end
  end

  # Every text the update stores, options and output labels and urls too.
  defp redact_fields(changes, task),
    do: Map.new(changes, fn {k, v} -> {k, redact_deep(v, task)} end)

  defp redact_deep(text, task) when is_binary(text), do: redact(text, task)
  defp redact_deep(list, task) when is_list(list), do: Enum.map(list, &redact_deep(&1, task))

  defp redact_deep(%{} = map, task),
    do: Map.new(map, fn {k, v} -> {redact_deep(k, task), redact_deep(v, task)} end)

  defp redact_deep(other, _task), do: other

  defp update_fields(given) do
    Enum.reduce_while(given, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case update_field(key, value) do
        {:ok, field, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        error -> {:halt, error}
      end
    end)
  end

  defp update_field("state", value) do
    with {:ok, state} <- one_of(value, "state", @worker_states), do: {:ok, "state", state}
  end

  defp update_field("report", value) do
    with {:ok, report} <- text(value, "report", @report_bytes), do: {:ok, "last_report", report}
  end

  defp update_field("question", value) do
    with {:ok, question} <- text(value, "question", @question_bytes),
         do: {:ok, "question", question}
  end

  defp update_field("options", values) do
    message = "options must be at most #{@max_options} strings of #{@option_bytes} bytes"

    with true <- is_list(values) and length(values) <= @max_options,
         true <- Enum.all?(values, &text?(&1, @option_bytes)) do
      {:ok, "options", values}
    else
      _ -> invalid(message)
    end
  end

  defp update_field("outputs", values) do
    message =
      "outputs must be at most #{@max_outputs} objects with a label (#{@title_bytes} bytes) " <>
        "and a url (#{@url_bytes} bytes)"

    with true <- is_list(values) and length(values) <= @max_outputs,
         true <- Enum.all?(values, &output?/1) do
      {:ok, "outputs", values}
    else
      _ -> invalid(message)
    end
  end

  defp output?(%{"label" => label, "url" => url} = output),
    do: map_size(output) == 2 and text?(label, @title_bytes) and text?(url, @url_bytes)

  defp output?(_), do: false

  # "working" with nothing running would never be resolved.
  defp can_work(s, task, "working") do
    if live?(s, task), do: :ok, else: invalid("state working needs a running job")
  end

  defp can_work(_s, _task, _state), do: :ok

  # --------------------------------------------------- message, stop, close

  # With `expected`, the text answers that question: it is checked here, in
  # the same call as the send, so a worker report that lands first (it is
  # handled by this process too) makes the answer refused, not misdirected.
  defp message(s, id, text, from, expected) do
    with {:ok, text} <- prompt(text),
         {:ok, expected} <- expected_question(expected),
         {:ok, task} <- fetch(s, id, :admin),
         :ok <- open(task),
         :ok <- own_agent(s, task) do
      # The job can end at any time: settle again before "job_id" is replaced.
      if live?(s, task),
        do: send_live(s, task, text, from, expected),
        else: answer_next(s, task, text, expected)
    end
  end

  defp send_live(s, task, text, from, nil), do: deliver(s, task, text, from)

  defp send_live(s, task, text, from, expected) do
    with :ok <- same_question(task, expected), do: answer_live(s, task, text, from)
  end

  defp answer_next(s, task, text, expected) do
    with {:ok, task} <- resolve_retry(s, task),
         :ok <- retry_resolved(task),
         settled = settle(s, task),
         :ok <- same_question(settled, expected) do
      resume(s, settled, text)
    end
  end

  defp retry_resolved(%{"pending_retry_job" => _id}), do: {:error, :server_unavailable}
  defp retry_resolved(_task), do: :ok

  # An answer is read now or not at all: it joins the running turn, or, if
  # the turn has just ended, becomes the next prompt (checked again against
  # the settled task). It is never queued for a hook or a later turn, which
  # the worker could read after asking another question.
  defp answer_live(s, task, text, from) do
    case deliver(s, task, text, from, join_only: true) do
      {:error, :idle} -> after_turn(s, task, text)
      {:error, :not_live} -> not_live(task)
      other -> other
    end
  end

  # The agent has no turn running, but the task's job may not be over (still
  # queued behind the concurrency limit, or its result not yet recorded): a
  # prompt now would run beside it. Only a finished job lets the answer
  # become the next prompt.
  defp after_turn(s, task, text) do
    settled = settle(s, task)

    if settled["settled_job"] == settled["job_id"] or not running?(s, settled),
      do: answer_next(s, settled, text, task["question"]),
      else: not_live(settled)
  end

  defp not_live(task), do: {:error, {:delivery_failed, task["agent"], :not_live}}

  defp expected_question(value), do: optional(value, "expected_question", @question_bytes)

  # Exact text, as task_get returns it, on a task still waiting for the
  # answer (needs_input): a report that moves on but keeps the text has
  # left the question behind. No current question never matches.
  defp same_question(_task, nil), do: :ok

  defp same_question(%{"state" => "needs_input", "question" => current}, expected)
       when is_binary(current),
       do: if(current == expected, do: :ok, else: {:error, :question_changed})

  defp same_question(_task, _expected), do: {:error, :question_changed}

  defp deliver(s, task, text, from, extra \\ []) do
    opts = [from: from, incarnation: task["incarnation"], server: s.server] ++ extra

    with {:ok, result} <- call(fn -> GenAgentServer.message(task["agent"], text, opts) end),
         do: {:ok, Map.put(result, "task_id", task["id"])}
  end

  # A task whose start was interrupted has no job yet: this text is the
  # worker's first prompt, so it gets the same closing line as task_start's.
  # The first prompt after a start whose prompt never reached the worker
  # (interrupted, or its job ended before it ran) carries the closing line.
  # The key itself is not kept, so that prompt carries a new one, replacing
  # the stored hash. A task from before report keys gets the line without one.
  defp resume(s, task, text) do
    with {:ok, prompt, task, retry_id} <- resume_prompt(s, task, text),
         {:ok, job_id} <- submit_resume(s, task, prompt, text, retry_id) do
      keyed? = prompt != text

      case link_submitted_resume(s, task, job_id, keyed?) do
        {:ok, _} ->
          {:ok, %{"route" => "prompt", "task_id" => task["id"], "job_id" => job_id}}

        error ->
          cancel(s, job_id)
          error
      end
    end
  end

  defp link_submitted_resume(s, %{"pending_retry_job" => id} = task, id, _keyed?) do
    case finished(s, id) do
      {job, code} -> link_observed_retry(s, task, job, code)
      nil -> link_resume(s, task, id, true)
    end
  end

  defp link_submitted_resume(s, task, id, keyed?), do: link_resume(s, task, id, keyed?)

  defp submit_resume(s, task, prompt, text, retry_id) do
    case submit(s, task, prompt, text, retry_id) do
      {:error, reason} = error when reason != :server_unavailable ->
        with {:ok, _} <- forget_retry(s, task), do: error

      result ->
        result
    end
  end

  defp link_resume(s, task, job_id, keyed?) do
    save(s, task, resumed_task(task, job_id, keyed?))
  end

  defp resumed_task(task, job_id, keyed?) do
    new = clear_question(%{task | "state" => "working", "job_id" => job_id})

    if keyed? and Map.has_key?(new, "report_key_hash"),
      do: new |> Map.put("key_job", job_id) |> Map.delete("key_delivered"),
      else: new
  end

  # The new key's hash is saved before the prompt carrying it is submitted,
  # along with the retry's job ID so recovery can find that exact job.
  defp resume_prompt(s, task, text) do
    cond do
      not key_undelivered?(s, task) ->
        {:ok, text, task, nil}

      Map.has_key?(task, "report_key_hash") ->
        key = new_key()
        retry_id = GenAgentServer.Jobs.new_id()

        keyed =
          task
          |> Map.put("report_key_hash", key_hash(key))
          |> Map.put("pending_retry_job", retry_id)

        with {:ok, saved} <- save(s, task, keyed),
             do: {:ok, text <> worker_note(task["id"], s.report_tool, key), saved, retry_id}

      true ->
        {:ok, text <> worker_note(task["id"], s.report_tool, nil), task, nil}
    end
  end

  defp stop(s, id, reason) do
    with {:ok, reason} <- optional(reason, "reason", @question_bytes),
         {:ok, task, new, hold} <- write_terminal_task(s, id, &stopped_task(s, &1, reason)) do
      finish_task_hold(s, hold, true)
      if running?(s, task), do: cancel(s, task["job_id"])
      {:ok, public(s, new, :admin)}
    end
  end

  defp stopped_task(s, task, reason) do
    report =
      reason ||
        if(task["state"] == "stopped", do: task["last_report"], else: "stopped by request")

    new = %{task | "state" => "stopped", "last_report" => report}

    clear_question(%{new | "settled_job" => task["job_id"]})
    |> key_delivery(job(s, task["job_id"]))
  end

  defp close(s, id, outcome, note, ack) do
    with {:ok, outcome} <- one_of(outcome, "outcome", @closed),
         {:ok, note} <- optional(note, "note", @question_bytes),
         {:ok, task} <- fetch_record(s, id, :admin),
         :ok <- open(task),
         :ok <- Manager.task_agent_ready(manager(s), task["agent"], task["incarnation"]) do
      close_while_held(s, task, &closed_task(&1, outcome, note), ack)
    end
  end

  defp close_while_held(s, task, change, ack) do
    id = task["id"]
    jobs = Module.concat(s.server, Jobs)
    token = make_ref()

    hold = fn ->
      GenAgentServer.Jobs.hold_task_close(
        jobs,
        id,
        task["agent"],
        task["incarnation"],
        token,
        ack
      )
    end

    with :ok <- call(hold),
         {:ok, task, new, stop_hold} <- write_terminal(s, task, change) do
      finish_task_hold(s, stop_hold, true)
      s = start_close_worker(s, task, token, stop_hold, ack)
      {:closing, {:ok, public(s, new, :admin)}, s}
    else
      {:error, _} = error ->
        finish_task_close(s, id, token)
        error
    end
  end

  defp cancel_closed_job(_s, id, {id, _, _}), do: :ok

  defp cancel_closed_job(s, id, :running_only) do
    if match?({:ok, %{"status" => "running"}, _}, published_job(s, id)), do: cancel(s, id)
  end

  defp cancel_closed_job(s, id, _hold) do
    case published_job(s, id) do
      {:ok, %{"status" => status}, _} when status not in @terminal -> cancel(s, id)
      _ -> :ok
    end
  end

  # The caller waits for the worker without depending on the Tasks mailbox.
  # Tasks keeps monitoring it so a failed attempt cannot strand the gate.
  defp start_close_worker(s, task, token, stop_hold, ack) do
    id = task["id"]
    owner = self()
    server = %{server: s.server}

    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          cancel_closed_job(server, task["job_id"], stop_hold)
          result = stop_agent(server, task)

          if result != {:error, :server_unavailable} do
            acknowledge_close(ack)
            finish_task_close(server, id, token)
          end

          send(owner, {:task_close_finished, id, self(), result})
        end,
        [{:monitor, [{:tag, {:task_close_worker, id}}]}]
      )

    put_in(s.close_workers[id], %{pid: pid, monitor: monitor, token: token, ack: ack})
  end

  defp finish_close_worker(s, id, worker, result) do
    if result in [:worker_exit, {:error, :server_unavailable}] do
      message = {:recover_task_close, id, worker.token, worker.ack}
      Process.send_after(self(), message, @retry_outcome_delay_ms)
      acknowledge_close(worker.ack)
    end

    %{s | close_workers: Map.delete(s.close_workers, id)}
  end

  defp acknowledge_close(nil), do: :ok
  defp acknowledge_close(ack), do: send(ack, {:task_close_ack, ack})

  defp finish_task_close(s, id, token),
    do: GenAgentServer.Jobs.finish_task_close(Module.concat(s.server, Jobs), id, token)

  defp finish_task_hold(_s, nil, _cancel?), do: :ok

  defp finish_task_hold(s, {id, _kind, token}, cancel?) do
    GenAgentServer.Jobs.finish_task_stop(Module.concat(s.server, Jobs), id, token, cancel?)
  end

  defp closed_task(task, outcome, note) do
    clear_question(%{
      task
      | "state" => outcome,
        "outcome" => outcome,
        "close_note" => note,
        "closed_at" => now(),
        "settled_job" => task["job_id"]
    })
  end

  defp write_terminal_task(s, id, change) do
    with {:ok, task} <- fetch_record(s, id, :admin),
         :ok <- open(task),
         do: write_terminal(s, task, change)
  end

  # A later prompt can change the linked job and its settlement before the
  # recovery message is handled. A superseded prompt must never start.
  defp obsolete_task_job?(%{"settled_job" => id}, id), do: true
  defp obsolete_task_job?(%{"job_id" => current}, id), do: current != id
  defp obsolete_task_job?(_task, _id), do: false

  defp write_terminal(s, %{"pending_retry_job" => retry} = task, change) do
    with :not_pending <- hold_terminal(s, task, retry, :retry, change),
         {:ok, task} <- resolve_retry(s, task) do
      write_current_terminal(s, task, change)
    end
  end

  defp write_terminal(s, task, change), do: write_current_terminal(s, task, change)

  defp write_current_terminal(s, task, change) do
    id = task["job_id"]

    case published_job(s, id) do
      {:ok, %{"status" => "queued"}, _code} ->
        case hold_terminal(s, task, id, :current_job, change) do
          :not_pending -> save_terminal(s, settle(s, task), change)
          result -> result
        end

      {:error, _} = error ->
        error

      _ ->
        save_terminal(s, settle(s, task), change)
    end
  end

  defp hold_terminal(s, task, id, kind, change) do
    jobs = Module.concat(s.server, Jobs)
    token = make_ref()
    hold = {id, kind, token}

    case call(fn -> GenAgentServer.Jobs.hold_task_stop(jobs, id, task["id"], kind, token) end) do
      :ok ->
        case save_terminal(s, settle(s, task), change) do
          {:ok, old, new, nil} ->
            {:ok, old, new, hold}

          {:error, _} = error ->
            finish_task_hold(s, hold, false)
            error
        end

      :not_pending ->
        :not_pending

      {:error, _} = error ->
        # A timed-out hold request can still reach Jobs.
        finish_task_hold(s, hold, false)
        error
    end
  end

  defp save_terminal(s, task, change) do
    new = task |> change.() |> Map.delete("pending_retry_job")
    with {:ok, new} <- save(s, task, new), do: {:ok, task, new, nil}
  end

  # ----------------------------------------------------------------- reads

  defp list_tasks(s, attrs, role) do
    with {:ok, filters} <- filters(attrs, ~w(state tag owner updated_since)),
         {:ok, limit} <- limit(attrs["limit"], 50, 200) do
      # A runner's rows are narrowed after the query, so it cannot be limited.
      filters = if role == :admin, do: Map.put(filters, :limit, limit), else: filters

      case s.mod.list(s.ref, filters) do
        {:ok, tasks} ->
          with {:ok, tasks} <- visible(tasks, s, role),
               do: {:ok, tasks |> Enum.take(limit) |> Enum.map(&Map.take(&1, @row))}

        {:error, reason} ->
          {:error, {:task_store_failed, reason}}
      end
    end
  end

  defp visible(tasks, _s, :admin), do: {:ok, tasks}

  defp visible(tasks, s, :runner) do
    with %{} = reachable <- call(fn -> GenAgentServer.runner_incarnations(server: s.server) end) do
      {:ok, Enum.filter(tasks, &same_launch?(&1, reachable[&1["agent"]]))}
    end
  end

  defp visible(tasks, s, {:scoped, scope}) do
    with %{} = reachable <-
           call(fn -> GenAgentServer.scope_incarnations(scope, server: s.server) end) do
      {:ok, Enum.filter(tasks, &same_launch?(&1, reachable[&1["agent"]]))}
    end
  end

  # Named by the caller: the task's agent, on the task's own launch (a later
  # agent under the same name is not the task's). The bound agent's launch is
  # read before the task, so a Manager stall answers the same for a stale
  # task, a missing one and the caller's own.
  # A runner's or scope's reach already holds the launch of every agent it
  # reaches (an agent it does not reach gets nil, which matches no task), so
  # only an admin caller asks the Manager.
  defp bound_launch(_s, [], _reach), do: {:ok, nil}

  defp bound_launch(s, [name | _] = sessions, reach) do
    cond do
      # Two different names: no task is both agents'.
      not Enum.all?(sessions, &(&1 == name)) -> {:ok, :none}
      is_map(reach) -> {:ok, reach[name]}
      true -> agent_launch(s, name)
    end
  end

  defp agent_launch(s, name) do
    case call(fn -> GenAgentServer.agent_incarnation(name, server: s.server) end) do
      {:error, :server_unavailable} = error -> error
      current -> {:ok, current}
    end
  end

  defp own_task(_task, [], _bound), do: :ok

  defp own_task(task, sessions, bound) do
    if Enum.all?(sessions, &(&1 == task["agent"])) and same_launch?(task, bound),
      do: :ok,
      else: {:error, {:unknown_task, task["id"]}}
  end

  # A missing identity never matches, not even another missing one.
  defp same_launch?(%{"incarnation" => inc}, current) when is_binary(inc), do: inc == current
  defp same_launch?(_task, _current), do: false

  defp changes(s, attrs) do
    with {:ok, filters} <- filters(attrs, ~w(tag owner)),
         {:ok, limit} <- limit(attrs["limit"], 50, 200),
         {:ok, cursor} <- cursor(attrs["cursor"]) do
      read_changes(s, cursor, filters, limit)
    end
  end

  defp read_changes(s, nil, filters, _limit) do
    case s.mod.snapshot(s.ref, filters, @snapshot_limit) do
      {:ok, {tasks, total, last}} ->
        snapshot = %{
          "tasks" => Enum.map(tasks, &Map.take(&1, @row)),
          "omitted_tasks" => total - length(tasks)
        }

        {:ok, %{"snapshot" => snapshot, "cursor" => Integer.to_string(last)}}

      {:error, reason} ->
        {:error, {:task_store_failed, reason}}
    end
  end

  defp read_changes(s, cursor, filters, limit) do
    case s.mod.changes(s.ref, cursor, filters, limit + 1) do
      {:ok, {_, last}} when cursor > last ->
        invalid("invalid task changes cursor")

      {:ok, {events, last}} ->
        {page, rest} = Enum.split(events, limit)
        # With nothing left to match, skip past the events the filters hid.
        next = if rest == [], do: last, else: List.last(page)["id"]

        {:ok, %{"events" => page, "cursor" => Integer.to_string(next), "has_more" => rest != []}}

      {:error, reason} ->
        {:error, {:task_store_failed, reason}}
    end
  end

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) and byte_size(value) in 1..18 do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> invalid("invalid task changes cursor")
    end
  end

  defp cursor(_), do: invalid("invalid task changes cursor")

  defp filters(attrs, keys) do
    keys
    |> Enum.reject(&is_nil(attrs[&1]))
    |> Enum.reduce_while({:ok, %{}}, fn key, {:ok, acc} ->
      case filter(key, attrs[key]) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, String.to_existing_atom(key), value)}}
        error -> {:halt, error}
      end
    end)
  end

  defp filter("state", value), do: one_of(value, "state", @states)
  defp filter("tag", value), do: text(value, "tag", @label_bytes)
  defp filter("owner", value), do: text(value, "owner", @label_bytes)

  # Stored times are UTC with microseconds, so they compare as strings.
  defp filter("updated_since", value) do
    with true <- is_binary(value),
         {:ok, at, _offset} <- DateTime.from_iso8601(value) do
      {microsecond, _precision} = at.microsecond
      {:ok, DateTime.to_iso8601(%{at | microsecond: {microsecond, 6}})}
    else
      _ -> invalid("updated_since must be an ISO 8601 time with an offset")
    end
  end

  defp limit(nil, default, _max), do: {:ok, default}
  defp limit(n, _default, max) when is_integer(n) and n >= 1 and n <= max, do: {:ok, n}
  defp limit(_, _, max), do: invalid("limit must be an integer from 1 to #{max}")

  # ------------------------------------------------------------- job state

  # A runner cannot tell a task whose agent it may not reach from no task.
  defp fetch(s, id, role) do
    with {:ok, task} <- fetch_record(s, id, role),
         {:ok, task} <- resolve_retry(s, task),
         do: {:ok, settle(s, task)}
  end

  defp fetch_record(s, id, role) do
    with true <- is_binary(id),
         {:ok, %{} = task} <- s.mod.get(s.ref, id),
         :ok <- reachable(s, task, role) do
      {:ok, task}
    else
      {:error, :unreachable} -> {:error, {:unknown_task, id}}
      {:error, :server_unavailable} = error -> error
      {:error, {:task_store_failed, _}} = error -> error
      {:error, reason} -> {:error, {:task_store_failed, reason}}
      _ -> {:error, {:unknown_task, id}}
    end
  end

  @doc false
  # The Manager lookups of an update (the caller's reach, and the launch of
  # the agent it is bound to), made in the caller's process before it calls
  # this one: a stalled Manager then holds up that caller, not every task
  # call queued behind it here. `server` is the instance name.
  def update_lookups(:admin, [], _server), do: {:ok, {:all, nil, nil}}

  def update_lookups(role, sessions, server) do
    s = %{server: server}

    with table when is_reference(table) <-
           Manager.incarnation_table(Module.concat(server, "Manager")),
         {:ok, reach} <- reach(s, role),
         {:ok, bound} <- bound_launch(s, sessions, reach) do
      {:ok, {reach, bound, table}}
    else
      :undefined -> {:error, :server_unavailable}
      {:error, _} = error -> error
    end
  end

  # For an update. The caller's reach is read before the task (by
  # update_lookups/3), so a stalled manager reads the same for a task that
  # exists outside it as for one that does not; and a task the caller may not
  # update is not settled.
  defp fetch_own(s, id, role, sessions, key, {reach, _bound, table} = lookups) do
    with :ok <- current_manager(table) do
      result = fetch_update_task(s, id, role, sessions, key, lookups)

      with :ok <- current_manager(table),
           {:ok, task} <- result,
           do: {:ok, settle(s, task), reach}
    end
  end

  defp fetch_update_task(s, id, role, sessions, key, {reach, bound, table}) do
    with :ok <- key_shape(key),
         {:ok, %{} = task} <- s.mod.get(s.ref, id),
         true <- reach == :all or same_launch?(task, reach[task["agent"]]),
         true <- key_holder?(task, role, key),
         :ok <- own_task(task, sessions, bound),
         :ok <- current_launch(task, table),
         {:ok, task} <- resolve_retry(s, task) do
      {:ok, task}
    else
      {:error, :server_unavailable} = error -> error
      {:error, {:unknown_task, _}} = error -> error
      {:error, {:invalid_task, _}} = error -> error
      {:error, {:task_store_failed, _}} = error -> error
      {:error, reason} -> {:error, {:task_store_failed, reason}}
      _ -> {:error, {:unknown_task, id}}
    end
  end

  # Check before and after reading the task so an expired generation is
  # reported consistently for existing and missing task IDs.
  defp current_manager(nil), do: :ok

  defp current_manager(table) do
    if :ets.info(table, :owner) == :undefined, do: {:error, :server_unavailable}, else: :ok
  end

  # The caller's label and scope decision stays fixed, but a retired agent
  # incarnation must never be used by a queued update. The table belongs to
  # the Manager that provided the lookups and disappears when it exits.
  defp current_launch(_task, nil), do: :ok

  defp current_launch(task, table) do
    with {:ok, current} <- Manager.current_incarnation(table, task["agent"]) do
      if same_launch?(task, current), do: :ok, else: {:error, {:unknown_task, task["id"]}}
    end
  end

  defp key_shape(nil), do: :ok
  defp key_shape(hash) when is_binary(hash) and byte_size(hash) == 64, do: :ok
  defp key_shape(_), do: invalid("report_key must be the key from the task's prompt")

  # A key given must be the task's, for any caller. Runners and scoped callers
  # must give one; admins may leave it out. A task from before report keys has
  # none, and keeps the reach rules alone until it closes.
  # The caller's key arrives hashed (the facade hashes it), so a crash report
  # of this process never holds it.
  defp key_holder?(%{"report_key_hash" => stored}, role, hash) when is_binary(stored) do
    if is_binary(hash),
      do: :crypto.hash_equals(hash, stored),
      else: role == :admin
  end

  defp key_holder?(_task, _role, hash), do: is_nil(hash)

  @doc false
  def key_hash(key), do: :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)

  # Was the prompt carrying the closing line never run? No job yet (an
  # interrupted start), or its job ended before it started.
  defp key_undelivered?(_s, %{"job_id" => nil}), do: true
  defp key_undelivered?(_s, %{"key_delivered" => delivered}), do: not delivered
  defp key_undelivered?(_s, %{"key_job" => nil}), do: false

  # Only a job seen to start counts as delivery: one that is gone (swept)
  # without a record of starting gets a new key, which costs nothing, since
  # no job of the task is running when a prompt is resumed.
  defp key_undelivered?(s, %{"key_job" => job_id}) when is_binary(job_id) do
    case call(fn -> GenAgentServer.get_job(job_id, server: s.server) end) do
      {:ok, %{"started_at" => started}} -> is_nil(started)
      _ -> true
    end
  end

  defp key_undelivered?(_s, _task), do: false

  defp reach(_s, :admin), do: {:ok, :all}

  defp reach(s, :runner),
    do: reach_map(call(fn -> GenAgentServer.runner_incarnations(server: s.server) end))

  defp reach(s, {:scoped, scope}),
    do: reach_map(call(fn -> GenAgentServer.scope_incarnations(scope, server: s.server) end))

  defp reach_map(%{} = reach), do: {:ok, reach}
  defp reach_map(error), do: error

  # A caller bound to its session agent sees only its own task: a parent is
  # another task (with its own agent), so its id is not shown. It is cleared
  # before the projection, so no parent is looked up. Others see a parent
  # their reach (read once, at the start) covers, checked without asking the
  # Manager again: a second call's timing would tell a task with a parent
  # from one without.
  defp own_public(s, task, :admin, [], _reach), do: public(s, task, :admin)

  defp own_public(s, task, role, [], reach) do
    parent = reached_parent(s, task["parent_id"], reach)
    %{public(s, %{task | "parent_id" => nil}, role) | "parent_id" => parent}
  end

  defp own_public(s, task, role, _sessions, _reach),
    do: public(s, %{task | "parent_id" => nil}, role)

  defp reached_parent(_s, nil, _reach), do: nil

  defp reached_parent(s, id, reach) do
    case s.mod.get(s.ref, id) do
      {:ok, %{} = parent} -> if same_launch?(parent, reach[parent["agent"]]), do: id
      _ -> nil
    end
  end

  defp reachable(_s, _task, :admin), do: :ok

  defp reachable(s, task, role) do
    case visible([task], s, role) do
      {:ok, []} -> {:error, :unreachable}
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp own_agent(s, task) do
    case call(fn -> GenAgentServer.agent_incarnation(task["agent"], server: s.server) end) do
      {:error, _} = error ->
        error

      current ->
        if same_launch?(task, current),
          do: :ok,
          else: {:error, {:unknown_agent, task["agent"]}}
    end
  end

  defp open(%{"state" => state}) when state in @closed, do: {:error, :task_closed}
  defp open(_task), do: :ok

  defp job(_s, nil), do: nil

  defp job(s, id) do
    case GenAgentServer.get_job(id, server: s.server) do
      {:ok, job} -> job
      _ -> nil
    end
  end

  # As job_get: a runner sees progress only of jobs a runner created.
  defp job_summary(s, task, role) do
    if job = job(s, task["job_id"]) do
      summary = JobView.summary(job)

      if role == :admin or
           GenAgentServer.job_created_by(job["id"], server: s.server) == :runner,
         do: summary,
         else: Map.delete(summary, "progress")
    end
  end

  # The task is still waiting for its job's outcome.
  defp live?(s, task), do: task["settled_job"] != task["job_id"] and running?(s, task)

  # The job can still be cancelled, whether or not the task waits for it.
  defp running?(s, task) do
    job = job(s, task["job_id"])
    job != nil and job["status"] not in @terminal
  end

  # After a cancel that did not answer, task_stop and task_close can be
  # repeated or the job cancelled directly.
  defp cancel(s, job_id),
    do: call(fn -> GenAgentServer.cancel(job_id, server: s.server) end)

  # Applies the outcome of the task's latest job, once.
  defp settle(_s, %{"state" => state} = task) when state in @closed, do: task
  # A start runs within one call, so one seen afterwards was cut short.
  defp settle(s, %{"state" => "not_started"} = task), do: interrupt_start(s, task)
  defp settle(_s, %{"job_id" => id, "settled_job" => id} = task), do: task
  defp settle(_s, %{"job_id" => id, "pending_retry_job" => id} = task), do: task

  defp settle(s, task) do
    case finished(s, task["job_id"]) do
      nil -> task
      outcome -> apply_outcome(s, task, outcome)
    end
  end

  # With the outcome a notification carried.
  defp settle(_s, %{"state" => state} = task, _outcome) when state in @closed, do: task
  defp settle(_s, %{"job_id" => id, "settled_job" => id} = task, _outcome), do: task
  defp settle(s, task, outcome), do: apply_outcome(s, task, outcome)

  # A notification still queued holds the outcome of a job evicted meanwhile.
  defp finished(s, id) do
    receive do
      {signal, %{"id" => ^id} = job, code}
      when signal in [:task_job_finished, :task_retry_finished] ->
        {job, code}
    after
      0 ->
        case GenAgentServer.job_record(id, server: s.server) do
          {%{"status" => status}, _code} = outcome when status in @terminal -> outcome
          _ -> nil
        end
    end
  end

  defp apply_outcome(s, task, {job, code}) do
    case save(s, task, outcome(task, job, code)) do
      {:ok, new} -> new
      {:error, _} -> task
    end
  end

  defp outcome(task, job, code) do
    task
    |> clear_retry(job["id"])
    |> key_delivery(job)
    |> settled_outcome(job, code)
  end

  defp clear_retry(%{"pending_retry_job" => id} = task, id),
    do: Map.delete(task, "pending_retry_job")

  defp clear_retry(task, _id), do: task

  # When the job carrying the key settles, whether it ever started: one that
  # did not gets the key again on the next prompt, even once it is swept.
  defp key_delivery(%{"key_job" => id} = task, %{"id" => id} = job),
    do: Map.put(task, "key_delivered", not is_nil(job["started_at"]))

  defp key_delivery(task, _job), do: task

  defp settled_outcome(task, %{"status" => "completed"} = job, _code) do
    new = %{task | "settled_job" => job["id"]}

    new =
      if task["report_job"] == job["id"],
        do: new,
        else: %{new | "last_report" => job_report(task, job)}

    if task["state"] == "working", do: %{new | "state" => "ready_for_review"}, else: new
  end

  defp settled_outcome(task, %{"status" => status} = job, code) do
    clear_question(%{
      task
      | "state" => "stopped",
        "last_report" => "job #{status}: #{code || status}",
        "settled_job" => job["id"]
    })
  end

  defp job_report(task, job) do
    job
    |> get_in(["result", "text"])
    |> bounded(@report_scan_bytes)
    |> redact(task)
    |> bounded(@report_bytes)
  end

  # A worker that repeats its prompt, or writes its key into a report, would
  # repeat the key. Check each possible start within a run of key characters,
  # including keys adjacent to other such characters.
  defp redact(text, %{"report_key_hash" => hash}) when is_binary(text) and is_binary(hash) do
    Regex.replace(@report_key_run, text, fn run ->
      redact_key_run(run, run, hash, [])
    end)
  end

  defp redact(text, _task), do: text

  defp redact_key_run(
         <<candidate::binary-size(@report_key_bytes), rest::binary>> = suffix,
         run,
         hash,
         parts
       ) do
    if :crypto.hash_equals(key_hash(candidate), hash) do
      prefix = binary_part(run, 0, byte_size(run) - byte_size(suffix))
      redact_key_run(rest, rest, hash, [@redacted_key, prefix | parts])
    else
      <<_byte, next::binary>> = suffix
      redact_key_run(next, run, hash, parts)
    end
  end

  defp redact_key_run(_suffix, run, _hash, parts) do
    [run | parts] |> Enum.reverse() |> IO.iodata_to_binary()
  end

  # A task left "working" with no job running cannot move again by itself.
  # Nothing is resubmitted.
  defp recover_open_tasks(s) do
    {:ok, tasks} = s.mod.list(s.ref, %{open: true})

    Enum.each(tasks, fn
      %{"state" => "not_started", "job_id" => nil} = task ->
        recover_start(s, task)

      %{"id" => id, "pending_retry_job" => retry} = task ->
        case reconcile_retry(s, task) do
          {:ok, task} ->
            recover(s, task, job(s, task["job_id"]))

          {:error, _} ->
            Process.send_after(self(), {:task_retry_decided, id, retry}, @retry_outcome_delay_ms)

          :accepting ->
            :ok
        end

      task ->
        recover(s, task, job(s, task["job_id"]))
    end)

    Map.new(tasks, &{&1["agent"], &1["incarnation"]})
  end

  defp resolve_retry(s, task) do
    case reconcile_retry(s, task) do
      :accepting -> {:error, :server_unavailable}
      result -> result
    end
  end

  defp reconcile_retry(s, %{"pending_retry_job" => id, "job_id" => id} = task) do
    reconcile_retry(s, task, id, fn -> published_job(s, id) end)
  end

  defp reconcile_retry(s, %{"pending_retry_job" => id} = task) do
    jobs = Module.concat(s.server, Jobs)

    reconcile_retry(s, task, id, fn ->
      call(fn -> GenAgentServer.Jobs.task_retry(jobs, id, task["id"]) end)
    end)
  end

  defp reconcile_retry(_s, task), do: {:ok, task}

  defp published_job(_s, nil), do: :missing

  defp published_job(s, id) do
    case GenAgentServer.job_record(id, server: s.server) do
      {job, code} -> {:ok, job, code}
      nil -> :missing
    end
  rescue
    ArgumentError -> {:error, :server_unavailable}
  end

  defp reconcile_retry(s, task, id, lookup) do
    case Map.fetch(s.retry_outcomes, id) do
      {:ok, retry} ->
        case apply_retry_outcome(s, task, %{retry | outcome: retry_result(retry, task)}) do
          :stale -> resolve_retained_retry(s, task, id, lookup.())
          result -> result
        end

      :error ->
        resolve_retained_retry(s, task, id, lookup.())
    end
  end

  defp resolve_retained_retry(s, %{"job_id" => current_job} = task, id, status) do
    case status do
      {:ok, %{"status" => "lost"} = job, _code} when current_job == id ->
        abandon(s, task, job)

      # Recovery can also load a durable admission whose refusal was not yet
      # deleted. A lost job with no start cannot prove the retry ran.
      {:ok, %{"status" => "lost", "started_at" => nil}, _code} when current_job != id ->
        retire_unsubmitted_retry(s, task)

      {:ok, %{"status" => status} = job, code} when status in @terminal ->
        link_observed_retry(s, task, job, code)

      {:ok, _job, _code} when current_job == id ->
        {:ok, task}

      {:ok, _job, _code} ->
        link_resume(s, task, id, true)

      :missing ->
        resolve_missing_retry(s, task, id)

      result ->
        result
    end
  end

  # Delayed reconciliation must not wait on Jobs inside the Tasks process.
  defp queue_retry_lookup(s, task_id, retry, delay) do
    if Map.has_key?(s.retry_lookups, retry) do
      s
    else
      token = make_ref()
      Process.send_after(self(), {:start_retry_lookup, task_id, retry, token}, delay)
      put_in(s.retry_lookups[retry], token)
    end
  end

  defp resolve_missing_retry(s, task, id) do
    receive do
      {:task_retry_finished, %{"id" => ^id} = job, code} ->
        link_observed_retry(s, task, job, code)
    after
      0 -> if task["job_id"] == id, do: abandon(s, task), else: retire_unsubmitted_retry(s, task)
    end
  end

  defp retire_unsubmitted_retry(s, %{"job_id" => id, "settled_job" => id} = task),
    do: forget_retry(s, task)

  # Keep the retry marker until the same write records the previous job.
  # Startup and delayed recovery can then retry the whole transition.
  defp retire_unsubmitted_retry(s, %{"pending_retry_job" => retry} = task) do
    # A caller queued during the failed write can run ahead of the cache handler.
    receive do
      {:retry_previous_job, ^retry, previous} -> save_previous_retry(s, task, previous)
    after
      0 -> observe_previous_retry(s, task)
    end
  end

  defp observe_previous_retry(s, task) do
    case finished(s, task["job_id"]) do
      {job, code} ->
        previous = %{
          label: task["id"],
          agent: task["agent"],
          previous?: true,
          outcome: {retry_outcome_job(task, job), code}
        }

        save_previous_retry(s, task, previous)

      nil ->
        if is_nil(job(s, task["job_id"])) do
          save(s, task, Map.delete(abandoned_task(task, nil), "pending_retry_job"))
        else
          forget_retry(s, task)
        end
    end
  end

  defp save_previous_retry(s, task, previous) do
    case apply_retry_outcome(s, task, previous) do
      {:ok, _} = saved ->
        saved

      {:error, _} = error ->
        send(self(), {:retry_previous_job, task["pending_retry_job"], previous})
        error

      :stale ->
        observe_previous_retry(s, task)
    end
  end

  defp link_observed_retry(s, task, job, code) do
    case link_finished_retry(s, task, job, code) do
      {:ok, _} = ok ->
        ok

      {:error, _} = error ->
        send(self(), {:task_retry_finished, retry_outcome_job(task, job), code})
        error
    end
  end

  defp link_finished_retry(s, %{"state" => state} = task, _job, _code) when state in @closed,
    do: forget_retry(s, task)

  defp link_finished_retry(s, %{"settled_job" => id} = task, %{"id" => id}, _code),
    do: forget_retry(s, task)

  defp link_finished_retry(s, %{"job_id" => id} = task, %{"id" => id} = job, code),
    do: save(s, task, outcome(task, job, code))

  defp link_finished_retry(s, task, job, code) do
    at = now()
    {resumed, resumed_events} = transition(task, resumed_task(task, job["id"], true), at)
    {finished, finished_events} = transition(resumed, outcome(resumed, job, code), at)

    with :ok <- write(s, finished, resumed_events ++ finished_events), do: {:ok, finished}
  end

  defp forget_retry(s, task), do: save(s, task, Map.delete(task, "pending_retry_job"))

  defp apply_retry_outcome(s, %{"job_id" => id} = task, %{
         previous?: true,
         outcome: {%{"id" => id} = job, code}
       }) do
    new =
      cond do
        task["settled_job"] == id -> task
        job["status"] == "lost" -> abandoned_task(task, job)
        true -> outcome(task, job, code)
      end

    save(s, task, Map.delete(new, "pending_retry_job"))
  end

  defp apply_retry_outcome(_s, _task, %{previous?: true}), do: :stale

  defp apply_retry_outcome(s, task, %{outcome: {job, code}}),
    do: link_finished_retry(s, task, job, code)

  # Once an unlinked retry is evicted, its notification may be the only copy
  # of the outcome. Keep it until the task store can accept the transition.
  defp store_retry_outcome(s, id, %{label: label, agent: agent} = retry) do
    case s.mod.get(s.ref, label) do
      {:ok, %{"pending_retry_job" => ^id, "agent" => ^agent} = task} ->
        retry = %{retry | outcome: retry_result(retry, task)}

        case apply_retry_outcome(s, task, retry) do
          {:ok, _} -> %{s | retry_outcomes: Map.delete(s.retry_outcomes, id)}
          {:error, _} -> keep_retry_outcome(s, id, retry)
          :stale -> %{s | retry_outcomes: Map.delete(s.retry_outcomes, id)}
        end

      {:error, _} ->
        keep_retry_outcome(s, id, retry)

      _ ->
        %{s | retry_outcomes: Map.delete(s.retry_outcomes, id)}
    end
  end

  defp keep_retry_outcome(s, id, retry) do
    unless Map.has_key?(s.retry_outcomes, id) do
      Process.send_after(self(), {:retry_finished_job, id}, @retry_outcome_delay_ms)
    end

    put_in(s.retry_outcomes[id], retry)
  end

  # If the first read failed, keep the bounded reply in the closure until the
  # task's report-key hash is available to redact it.
  defp retry_result(%{outcome: prepare}, task) when is_function(prepare, 1), do: prepare.(task)
  defp retry_result(%{outcome: outcome}, _task), do: outcome

  defp retry_outcome_job(task, job) do
    job
    |> Map.take(~w(id label agent status started_at))
    |> Map.put("result", %{"text" => job_report(task, job)})
  end

  # The start was cut short. Only a job submitted here is adopted: a label
  # could be anyone's.
  defp recover_start(s, task) do
    jobs = GenAgentServer.list_jobs(server: s.server, agent: task["agent"], limit: 1_000_000)

    job =
      Enum.find(jobs, fn %{"id" => id} ->
        GenAgentServer.job_private(id, :task_id, server: s.server) == task["id"]
      end)

    if job do
      new = %{task | "state" => "working", "job_id" => job["id"], "updated_at" => now()}
      new = if Map.has_key?(new, "key_job"), do: %{new | "key_job" => job["id"]}, else: new
      :ok = write(s, new, started_events(new))
      recover(s, new, job)
    else
      interrupt_start(s, task)
    end
  end

  defp recover(s, %{"job_id" => id, "pending_retry_job" => id} = task, nil),
    do: resolve_missing_retry(s, task, id)

  defp recover(_s, %{"job_id" => id, "pending_retry_job" => id} = task, _job), do: task

  defp recover(s, task, nil) do
    case finished(s, task["job_id"]) do
      nil -> abandon(s, task)
      result -> settle(s, task, result)
    end
  end

  defp recover(s, task, %{"status" => "lost"}), do: abandon(s, task)
  defp recover(s, task, _job), do: settle(s, task)

  # The job did not survive the restart. A task waiting on someone else keeps
  # its state and question, whether or not the job store remembers the job.
  defp abandon(s, task), do: abandon(s, task, job(s, task["job_id"]))

  defp abandon(s, task, job), do: save(s, task, abandoned_task(task, job))

  defp abandoned_task(task, job) do
    id = task["job_id"]
    new = task |> Map.put("settled_job", id) |> clear_retry(id) |> key_delivery(job)

    if task["state"] == "working",
      do: %{new | "state" => "stopped", "last_report" => "server restarted"},
      else: new
  end

  # ---------------------------------------------------------------- saving

  # One event per visible change, in the same write as the record.
  defp save(_s, task, task), do: {:ok, task}

  defp save(s, old, new) do
    {new, events} = transition(old, new, now())
    with :ok <- write(s, new, events), do: {:ok, new}
  end

  defp transition(old, new, at) do
    kind =
      cond do
        old["state"] != new["state"] -> "task." <> new["state"]
        Map.take(old, @content) != Map.take(new, @content) -> "task.updated"
        true -> nil
      end

    new = if kind, do: %{new | "updated_at" => at}, else: new
    events = if kind, do: [event(new, kind, at)], else: []
    {new, events}
  end

  defp write(s, task, events) do
    case s.mod.commit(s.ref, task, events) do
      :ok ->
        :ok

      {:error, reason} ->
        log_write_failure(reason)
        {:error, {:task_store_failed, reason}}
    end
  end

  defp log_write_failure(reason) do
    Logger.error(
      "gen_agent_server: task store write failed: #{GenAgentServer.PublicError.describe(reason)}"
    )
  end

  # Never prompts, reports or questions.
  defp event(task, kind, at) do
    %{
      "task_id" => task["id"],
      "kind" => kind,
      "payload" => task |> Map.take(~w(state owner tags title)) |> Map.put("task_id", task["id"]),
      "at" => at
    }
  end

  # Tasks recorded before labels existed read as having none.
  defp public(_s, task, :admin), do: task |> Map.drop(@private) |> Map.put_new("labels", %{})

  # A scoped caller gets the runner projection, with parents it reaches, and
  # no labels: those given at start may predate its reach (a relabel), as
  # with job labels.
  defp public(s, task, {:scoped, _} = role) do
    task = task |> Map.drop(@private ++ @content) |> Map.put("labels", %{})
    %{task | "parent_id" => visible_parent(s, task["parent_id"], role)}
  end

  defp public(s, task, :runner) do
    task = task |> Map.drop(@private ++ @content) |> Map.put_new("labels", %{})
    %{task | "parent_id" => visible_parent(s, task["parent_id"], :runner)}
  end

  # A parent the caller cannot reach looks like no parent.
  defp visible_parent(_s, nil, _role), do: nil

  defp visible_parent(s, id, role) do
    with {:ok, %{} = parent} <- s.mod.get(s.ref, id),
         :ok <- reachable(s, parent, role) do
      id
    else
      _ -> nil
    end
  end

  defp random_hex(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  defp clear_question(task), do: %{task | "question" => nil, "options" => []}

  # ------------------------------------------------------------ validation

  defp invalid(message), do: {:error, {:invalid_task, message}}

  # Absent (or JSON null) is no labels; anything else must be valid labels.
  defp labels(nil), do: {:ok, %{}}

  defp labels(labels) do
    with :ok <- GenAgentServer.Labels.validate(labels), do: {:ok, labels}
  end

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) in 1..max and String.valid?(value)

  defp text(value, field, max) do
    if text?(value, max),
      do: {:ok, value},
      else: invalid("#{field} must be 1 to #{max} bytes of UTF-8")
  end

  defp optional(nil, _field, _max), do: {:ok, nil}
  defp optional(value, field, max), do: text(value, field, max)

  defp prompt(value) do
    if is_binary(value) and value != "" and String.valid?(value),
      do: {:ok, value},
      else: invalid("prompt and text must be non-empty UTF-8")
  end

  defp one_of(value, field, allowed) do
    value = if is_atom(value) and value != nil, do: Atom.to_string(value), else: value

    if value in allowed,
      do: {:ok, value},
      else: invalid("#{field} must be one of #{Enum.join(allowed, ", ")}")
  end

  defp tags(values) do
    if is_list(values) and length(values) <= @max_tags and
         Enum.all?(values, &text?(&1, @label_bytes)),
       do: {:ok, values |> Enum.uniq() |> Enum.sort()},
       else: invalid("tags must be at most #{@max_tags} strings of #{@label_bytes} bytes")
  end

  defp object(%{} = map), do: {:ok, map}
  defp object(_), do: invalid("options must be an object")

  defp boolean(value, _field) when is_boolean(value), do: {:ok, value}
  defp boolean(_, field), do: invalid("#{field} must be a boolean")

  defp bounded(nil, _max), do: nil

  defp bounded(value, max) when byte_size(value) <= max, do: String.replace_invalid(value, "")

  defp bounded(value, max) do
    prefix = binary_part(value, 0, max)

    if String.valid?(prefix) do
      :binary.copy(prefix)
    else
      value |> utf8_prefix(max, []) |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  # Invalid bytes do not use up the output budget. Stop before a code point
  # that would cross the limit.
  defp utf8_prefix(<<codepoint::utf8, rest::binary>>, remaining, parts) do
    encoded = <<codepoint::utf8>>
    size = byte_size(encoded)

    if size <= remaining,
      do: utf8_prefix(rest, remaining - size, [encoded | parts]),
      else: parts
  end

  defp utf8_prefix(<<_invalid, rest::binary>>, remaining, parts) when remaining > 0,
    do: utf8_prefix(rest, remaining, parts)

  defp utf8_prefix(_rest, _remaining, parts), do: parts

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
