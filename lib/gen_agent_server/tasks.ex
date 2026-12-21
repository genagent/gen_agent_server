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

  alias GenAgentServer.JobView

  @closed ~w(done dropped)
  @states ~w(not_started working needs_input ready_for_review stopped) ++ @closed
  @worker_states ~w(working needs_input ready_for_review stopped)
  @priorities ~w(normal important can_wait)
  @terminal ~w(completed failed cancelled interrupted lost)
  @outcome_retry_ms 1_000
  @max_pending_outcomes 1_000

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

  # The worker's report key is stored only as `report_key_hash`; the key
  # itself lives only in the call that submits the prompt carrying it.
  # `key_job` is that prompt's job. Neither is ever returned.
  # `key_delivered` records, when `key_job` settles, whether it started.
  @private ~w(report_job settled_job idempotency_hash incarnation report_key_hash key_job key_delivered)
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

    case mod.init(args) do
      {:ok, ref} ->
        s = %{
          mod: mod,
          ref: ref,
          server: Keyword.fetch!(opts, :server),
          report_tool: Keyword.fetch!(opts, :report_tool),
          pending_outcomes: :ets.new(:task_outcomes, [:ordered_set, :private]),
          outcome_retry_scheduled?: false,
          outcome_retry_cursor: nil
        }

        recover(s)
        {:ok, s}

      {:error, reason} ->
        {:stop, {:task_store_init_failed, reason}}
    end
  end

  @impl true
  def terminate(_reason, s), do: s.mod.close(s.ref)

  @impl true
  def handle_info({:task_job_finished, task_id, job, code}, s) do
    settle_notified(s, task_id, job, code)
    {:noreply, s}
  end

  def handle_info(:schedule_task_outcomes, s) do
    if not s.outcome_retry_scheduled? and :ets.info(s.pending_outcomes, :size) > 0 do
      Process.send_after(self(), :retry_task_outcome, @outcome_retry_ms)
      {:noreply, %{s | outcome_retry_scheduled?: true}}
    else
      {:noreply, s}
    end
  end

  def handle_info(:retry_task_outcome, s) do
    pending = s.pending_outcomes

    id =
      case :ets.next(pending, s.outcome_retry_cursor) do
        :"$end_of_table" -> :ets.first(pending)
        id -> id
      end

    case :ets.lookup(pending, id) do
      [{^id, task_id, job, code}] ->
        settle_notified(s, task_id, job, code)
        # One store attempt per turn. A failed retry backs off before touching
        # the next row so calls already waiting in the mailbox can run.
        delay = if :ets.member(pending, id), do: @outcome_retry_ms, else: 0
        Process.send_after(self(), :retry_task_outcome, delay)
        {:noreply, %{s | outcome_retry_cursor: id}}

      [] ->
        {:noreply, %{s | outcome_retry_scheduled?: false, outcome_retry_cursor: nil}}
    end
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
  def handle_call({:update, id, attrs, role, sessions}, _from, s) do
    reply =
      with {:ok, task, reach} <- fetch_own(s, id, role, sessions, attrs["report_key_hash"]),
           :ok <- open(task),
           {:ok, new} <- apply_update(s, task, attrs),
           {:ok, new} <- save(s, task, new) do
        {:ok, own_public(s, new, role, sessions, reach)}
      end

    {:reply, reply, s}
  end

  def handle_call({:message, id, text, from, expected}, _from, s),
    do: {:reply, message(s, id, text, from, expected), s}

  def handle_call({:stop, id, reason}, _from, s), do: {:reply, stop(s, id, reason), s}

  def handle_call({:close, id, outcome, note}, _from, s),
    do: {:reply, close(s, id, outcome, note), s}

  def handle_call({:changes, attrs}, _from, s), do: {:reply, changes(s, attrs), s}

  # ----------------------------------------------------------------- start

  defp start_task(s, attrs) do
    with {:ok, spec} <- start_spec(attrs),
         :new <- existing(s, spec),
         :ok <- parent(s, spec.fields["parent_id"]) do
      launch(s, spec)
    else
      {:existing, task} -> {:ok, public(s, settle(s, task), :admin)}
      error -> error
    end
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

  # `:task_id` marks the job as submitted here; recovery trusts nothing else.
  # `preview` is what the job keeps as its prompt preview: the prompt without
  # the closing line, so the key is not in the job store.
  defp submit(s, task, prompt, preview) do
    opts = [
      preview: preview,
      label: task["id"],
      task_id: task["id"],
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
         {:ok, task} <- visible_task(s, id, :admin),
         {:ok, task} <- settle_saved(s, task),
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
    with {:ok, settled} <- settle_saved(s, task),
         :ok <- same_question(settled, expected),
         do: resume(s, settled, text)
  end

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
    with {:ok, prompt, task} <- resume_prompt(s, task, text),
         {:ok, job_id} <- submit(s, task, prompt, text) do
      keyed? = prompt != text

      new = clear_question(%{task | "state" => "working", "job_id" => job_id})

      new =
        if keyed? and Map.has_key?(new, "report_key_hash"),
          do: new |> Map.put("key_job", job_id) |> Map.delete("key_delivered"),
          else: new

      case save(s, task, new) do
        {:ok, _} ->
          {:ok, %{"route" => "prompt", "task_id" => task["id"], "job_id" => job_id}}

        error ->
          cancel(s, job_id)
          error
      end
    end
  end

  # The new key's hash is saved before the prompt carrying it is submitted,
  # so no prompt ever carries a key the store does not match.
  defp resume_prompt(s, task, text) do
    cond do
      not key_undelivered?(s, task) ->
        {:ok, text, task}

      Map.has_key?(task, "report_key_hash") ->
        key = new_key()
        keyed = %{task | "report_key_hash" => key_hash(key)}

        with {:ok, saved} <- save(s, task, keyed),
             do: {:ok, text <> worker_note(task["id"], s.report_tool, key), saved}

      true ->
        {:ok, text <> worker_note(task["id"], s.report_tool, nil), task}
    end
  end

  defp stop(s, id, reason) do
    with {:ok, reason} <- optional(reason, "reason", @question_bytes),
         {:ok, task} <- fetch(s, id, :admin),
         :ok <- open(task) do
      report =
        reason ||
          if(task["state"] == "stopped", do: task["last_report"], else: "stopped by request")

      new = %{task | "state" => "stopped", "last_report" => report}
      new = clear_question(%{new | "settled_job" => task["job_id"]})
      new = key_delivery(new, key_delivery_job(s, task["job_id"]))

      with {:ok, new} <- save(s, task, new) do
        if running?(s, task), do: cancel(s, task["job_id"])
        {:ok, public(s, new, :admin)}
      end
    end
  end

  defp close(s, id, outcome, note) do
    with {:ok, outcome} <- one_of(outcome, "outcome", @closed),
         {:ok, note} <- optional(note, "note", @question_bytes),
         {:ok, task} <- fetch(s, id, :admin),
         :ok <- open(task) do
      new =
        clear_question(%{
          task
          | "state" => outcome,
            "outcome" => outcome,
            "close_note" => note,
            "closed_at" => now(),
            "settled_job" => task["job_id"]
        })

      with {:ok, new} <- save(s, task, new) do
        if running?(s, task), do: cancel(s, task["job_id"])
        stop_agent(s, task)
        {:ok, public(s, new, :admin)}
      end
    end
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

  defp fetch(s, id, role) do
    with {:ok, task} <- visible_task(s, id, role), do: {:ok, settle(s, task)}
  end

  # A runner cannot tell a task whose agent it may not reach from no task.
  defp visible_task(s, id, role) do
    with true <- is_binary(id),
         {:ok, %{} = task} <- s.mod.get(s.ref, id),
         :ok <- reachable(s, task, role) do
      {:ok, task}
    else
      {:error, :unreachable} -> {:error, {:unknown_task, id}}
      {:error, :server_unavailable} = error -> error
      {:error, reason} -> {:error, {:task_store_failed, reason}}
      _ -> {:error, {:unknown_task, id}}
    end
  end

  # For an update. The caller's reach is read before the task, so a stalled
  # manager reads the same for a task that exists outside it as for one that
  # does not; and a task the caller may not update is not settled.
  defp fetch_own(s, id, role, sessions, key) do
    with true <- is_binary(id),
         :ok <- key_shape(key),
         {:ok, reach} <- reach(s, role),
         {:ok, bound} <- bound_launch(s, sessions, reach),
         {:ok, %{} = task} <- s.mod.get(s.ref, id),
         true <- reach == :all or same_launch?(task, reach[task["agent"]]),
         true <- key_holder?(task, role, key),
         :ok <- own_task(task, sessions, bound) do
      {:ok, settle(s, task), reach}
    else
      {:error, :server_unavailable} = error -> error
      {:error, {:unknown_task, _}} = error -> error
      {:error, {:invalid_task, _}} = error -> error
      {:error, reason} -> {:error, {:task_store_failed, reason}}
      _ -> {:error, {:unknown_task, id}}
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

  defp settle_notified(s, task_id, %{"id" => id} = job, code) do
    case s.mod.get(s.ref, task_id) do
      {:ok, %{"job_id" => ^id} = task} -> settle(s, task, {job, code})
      {:ok, _} -> :ets.delete(s.pending_outcomes, id)
      {:error, _} -> defer_outcome(s, task_id, job, code, nil)
    end
  end

  # Applies the outcome of the task's latest job, once.
  defp settle(s, task) do
    case settle_saved(s, task) do
      {:ok, new} -> new
      {:error, _} -> task
    end
  end

  defp settle_saved(_s, %{"state" => state} = task) when state in @closed, do: {:ok, task}
  # A start runs within one call, so one seen afterwards was cut short.
  defp settle_saved(s, %{"state" => "not_started"} = task), do: {:ok, interrupt_start(s, task)}
  defp settle_saved(_s, %{"job_id" => id, "settled_job" => id} = task), do: {:ok, task}

  defp settle_saved(s, task) do
    case finished(s, task["job_id"]) do
      nil -> {:ok, task}
      outcome -> apply_outcome(s, task, outcome)
    end
  end

  # With the outcome a notification carried.
  defp settle(s, %{"state" => state, "job_id" => id}, _outcome) when state in @closed,
    do: :ets.delete(s.pending_outcomes, id)

  defp settle(s, %{"job_id" => id, "settled_job" => id}, _outcome),
    do: :ets.delete(s.pending_outcomes, id)

  defp settle(s, task, outcome), do: apply_outcome(s, task, outcome)

  defp finished(s, id) do
    pending_outcome(s, id) || finished_job(s, id)
  end

  defp pending_outcome(s, id) do
    case :ets.lookup(s.pending_outcomes, id) do
      [{^id, _task_id, job, code}] -> {job, code}
      [] -> nil
    end
  end

  defp key_delivery_job(s, id) do
    case pending_outcome(s, id) do
      {job, _code} -> job
      nil -> job(s, id)
    end
  end

  # Jobs sends the notification before eviction. Check the mailbox after
  # reading Jobs so a sweep between the two checks cannot hide the result.
  defp finished_job(s, id) do
    case GenAgentServer.job_record(id, server: s.server) do
      {%{"status" => status}, _code} = outcome when status in @terminal -> outcome
      _ -> queued_outcome(id)
    end
  end

  defp queued_outcome(id) do
    receive do
      {:task_job_finished, _task_id, %{"id" => ^id} = job, code} -> {job, code}
    after
      0 -> nil
    end
  end

  defp apply_outcome(s, task, {job, code}) do
    case save(s, task, outcome(task, job, code)) do
      {:ok, _} = saved ->
        :ets.delete(s.pending_outcomes, job["id"])
        saved

      {:error, _} = error ->
        defer_outcome(s, task["id"], job, code, task)
        error
    end
  end

  # Keep one result per job even if task reads also try to settle it. Only keep
  # the fields settlement uses, and share one retry timer across pending jobs.
  defp defer_outcome(s, task_id, %{"id" => id} = job, code, task) do
    pending = s.pending_outcomes

    cond do
      :ets.member(pending, id) ->
        :ets.insert(pending, {id, task_id, compact_outcome(job, task), code})

      :ets.info(pending, :size) < @max_pending_outcomes ->
        :ets.insert(pending, {id, task_id, compact_outcome(job, task), code})
        send(self(), :schedule_task_outcomes)

      true ->
        Logger.warning("gen_agent_server: task settlement retry limit reached for #{id}")
    end
  end

  defp compact_outcome(job, nil) do
    text = job |> get_in(["result", "text"]) |> bounded(@report_scan_bytes)
    compact_outcome_job(job, text)
  end

  defp compact_outcome(job, task), do: compact_outcome_job(job, outcome_report(job, task))

  defp compact_outcome_job(job, text) do
    summary = Map.take(job, ~w(id status started_at))

    if is_binary(text),
      do: Map.put(summary, "result", %{"text" => :binary.copy(text)}),
      else: summary
  end

  defp outcome(task, job, code), do: task |> key_delivery(job) |> settled_outcome(job, code)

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
        else: %{new | "last_report" => outcome_report(job, task)}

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

  defp outcome_report(job, task) do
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
  defp recover(s) do
    {:ok, tasks} = s.mod.list(s.ref, %{open: true})

    Enum.each(tasks, fn
      %{"state" => "not_started", "job_id" => nil} = task -> recover_start(s, task)
      task -> recover(s, task, job(s, task["job_id"]))
    end)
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

  defp recover(s, task, nil), do: abandon(s, task)
  defp recover(s, task, %{"status" => "lost"}), do: abandon(s, task)
  defp recover(s, task, _job), do: settle(s, task)

  # The job did not survive the restart. A task waiting on someone else keeps
  # its state and question, whether or not the job store remembers the job.
  defp abandon(s, task) do
    new = key_delivery(%{task | "settled_job" => task["job_id"]}, job(s, task["job_id"]))

    new =
      if task["state"] == "working",
        do: %{new | "state" => "stopped", "last_report" => "server restarted"},
        else: new

    save(s, task, new)
  end

  # ---------------------------------------------------------------- saving

  # One event per visible change, in the same write as the record.
  defp save(_s, task, task), do: {:ok, task}

  defp save(s, old, new) do
    kind =
      cond do
        old["state"] != new["state"] -> "task." <> new["state"]
        Map.take(old, @content) != Map.take(new, @content) -> "task.updated"
        true -> nil
      end

    at = now()
    new = if kind, do: %{new | "updated_at" => at}, else: new
    events = if kind, do: [event(new, kind, at)], else: []

    with :ok <- write(s, new, events), do: {:ok, new}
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
