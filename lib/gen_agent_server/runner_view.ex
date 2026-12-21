defmodule GenAgentServer.RunnerView do
  @moduledoc """
  What a runner may see of jobs and errors: the rules the MCP adapter
  applies to runner responses, public for hosts that serve runners from
  in-VM reads (a web UI, a chat bot) instead of MCP.

  Read jobs with `get_job/2`, `await/3` and `list_jobs/1`: each checks
  which jobs the caller may see and projects what it may read of them, so
  the two steps cannot be split. Render an error with `error_text/2`.

      opts = [actor: :runner]

      case GenAgentServer.RunnerView.get_job(id, opts) do
        {:ok, job} -> {:ok, job}
        {:error, reason} -> {:error, GenAgentServer.RunnerView.error_text(reason, opts)}
      end

  Options, for every function:

    * `:actor`: `:runner` (the default here) for the plain runner token, or
      `:admin` to get jobs and errors as an admin would.
    * `:scope`: a `GenAgentServer.Scope` for a scoped principal; it implies
      the runner role.
    * `:server`: the instance (default `GenAgentServer`).
    * `:view` (reads only): `:full` (default) or `:summary`. The summary is
      taken of the projected job, so it never shows more.

  Anything other than `:admin` or `:runner` for `:actor`, or a `:role` key
  (the name the agent read functions use), raises `ArgumentError` rather
  than fall back to a wider view.

  For the runner role:

    * Visibility: a job the caller may not see reads as
      `{:error, {:unknown_job, id}}` or is left out of a list (see
      `GenAgentServer.job_hidden_from_runners?/2` and the scope rules).
    * `job/2`: full details only for jobs the caller created (the plain
      runner token: jobs created with the runner role and no principal; a
      scoped principal: its own jobs). Their `error` becomes a
      server-defined code (`"backend_error"` when none applies) and
      `error_info` is dropped; lineage links to jobs the caller cannot see
      read as `nil`. Any other job is reduced to metadata (`id`, `label`,
      `agent`, `status`, the three timestamps, `usage`, `cost_usd`). Labels
      appear only where `GenAgentServer.job_labels_visible?/2` allows.
    * `list_entry/2`: the same rule over the compact `brief/1` shape.
    * `error_text/2`: only errors the server itself produced are described;
      backend errors become fixed codes, and anything unrecognized reads
      `"request failed (request_failed)"`.

  `job/2` and `list_entry/2` project a job without checking that the caller
  may see it; prefer the read functions, which do.
  """

  alias GenAgentServer.{PublicError, Scope}

  @runner_visible ~w(id label agent status submitted_at started_at finished_at usage cost_usd)

  @typedoc "Options: `:actor`, `:scope`, `:server`, and `:view` for reads (see the module doc)."
  @type opts :: keyword()

  @doc """
  Read a job as the caller may see it: `GenAgentServer.get_job/2` with the
  caller's visibility, then `job/2`, then the `:view`.
  """
  @spec get_job(String.t(), opts()) :: {:ok, map()} | {:error, term()}
  def get_job(job_id, opts \\ []) do
    with {:ok, opts, view} <- read_opts(opts),
         {:ok, job} <- GenAgentServer.get_job(job_id, facade_opts(opts)) do
      {:ok, project(job, opts, view)}
    end
  end

  @doc """
  Wait up to `timeout` ms for a job, as `GenAgentServer.await/3`, and return
  it as the caller may see it. Visibility is checked before and after the
  wait.
  """
  @spec await(String.t(), non_neg_integer(), opts()) :: {:ok, map()} | {:error, term()}
  def await(job_id, timeout \\ 300_000, opts \\ []) do
    with {:ok, opts, view} <- read_opts(opts),
         {:ok, job} <- GenAgentServer.await(job_id, timeout, facade_opts(opts)) do
      {:ok, project(job, opts, view)}
    end
  end

  @doc "Wait for a job set and project its snapshots for the caller."
  def await_many(ids, mode, timeout \\ 300_000, opts \\ []) do
    with {:ok, opts, view} <- read_opts(opts),
         {:ok, jobs} <- GenAgentServer.await_many(ids, mode, timeout, facade_opts(opts)) do
      ids = for job <- jobs, key <- ~w(parent_job root_job), id = job[key], is_binary(id), do: id
      visible = ids |> Enum.uniq() |> GenAgentServer.visible_job_ids(opts) |> MapSet.new()

      {:ok,
       Enum.map(jobs, fn job ->
         job |> job_details(opts, visible) |> GenAgentServer.JobView.apply(view)
       end)}
    end
  end

  @doc """
  List jobs as the caller may see them: `GenAgentServer.list_jobs/1`
  (filters `:agent`, `:status`, `:labels`, `:limit`) with the caller's
  visibility, each entry as `list_entry/2` gives it, or with
  `view: :summary` the compact summaries runners get from `job_list`.
  Returns `{:error, :invalid_view}` or `{:error, {:invalid_labels, _}}`
  for a bad option.
  """
  @spec list_jobs(opts()) :: [map()] | {:error, term()}
  def list_jobs(opts \\ []) do
    with {:ok, opts, view} <- read_opts(opts),
         jobs when is_list(jobs) <-
           GenAgentServer.list_jobs(Keyword.put(facade_opts(opts), :view, view)) do
      case view do
        :summary ->
          jobs

        :full ->
          opts = with_reach(opts)
          Enum.map(jobs, &list_entry(&1, opts))
      end
    end
  end

  @doc "A job as the caller may see it (see the module doc)."
  @spec job(map(), opts()) :: map()
  def job(job, opts \\ []) do
    job_details(job, check!(opts), nil)
  end

  defp job_details(job, opts, visible_lineage) do
    cond do
      not runner?(opts) ->
        job

      not full_details?(job, opts) ->
        job |> Map.take(@runner_visible) |> runner_labels(job, opts)

      true ->
        code = GenAgentServer.job_error_code(job["id"], server: server(opts))

        job
        |> Map.replace("error", job["error"] && (code || "backend_error"))
        |> Map.replace("error_info", nil)
        |> runner_lineage(opts, visible_lineage)
        |> runner_labels(job, opts)
    end
  end

  @doc "A list entry as the caller may see it: `job/2`'s rule over `brief/1`."
  @spec list_entry(map(), opts()) :: map()
  def list_entry(job, opts \\ []) do
    opts = check!(opts)

    cond do
      not runner?(opts) ->
        brief(job)

      not full_details?(job, opts) ->
        job |> Map.take(@runner_visible) |> runner_labels(job, opts)

      true ->
        job |> brief() |> runner_lineage(opts) |> runner_labels(job, opts)
    end
  end

  @doc """
  The compact shape of a job for lists: id, agent, status, label, labels,
  prompt, submitted and finished times, progress counters (without per-event
  timestamps), and lineage.
  """
  @spec brief(map()) :: map()
  def brief(job) do
    job
    |> Map.take(
      ~w(id agent status label labels prompt submitted_at finished_at progress parent_job root_job depth)
    )
    |> Map.update!("progress", &Map.take(&1, ~w(events tool_calls last_activity)))
  end

  @doc """
  An error reason as text. With the runner role only server-produced errors
  are described (default deny); with the admin role every reason is.
  """
  @spec error_text(term(), opts()) :: String.t()
  def error_text(reason, opts \\ []) do
    if runner?(check!(opts)),
      do: reason |> runner_safe() |> render_safe(),
      else: describe(reason)
  end

  defp runner?(opts), do: opts[:actor] == :runner or match?(%Scope{}, opts[:scope])

  # Never widen the view on a misnamed or unknown option.
  defp check!(opts) do
    if Keyword.has_key?(opts, :role),
      do: raise(ArgumentError, "RunnerView takes :actor (:admin or :runner), not :role")

    unless is_nil(opts[:scope]) or match?(%Scope{}, opts[:scope]),
      do: raise(ArgumentError, "scope: must be a GenAgentServer.Scope or nil")

    case Keyword.get(opts, :actor, :runner) do
      actor when actor in [:admin, :runner] ->
        Keyword.put(opts, :actor, actor)

      other ->
        raise ArgumentError, "invalid :actor #{inspect(other)} (expected :admin or :runner)"
    end
  end

  # Reads compute their own reach; one supplied by the caller is ignored.
  defp read_opts(opts) do
    opts = opts |> check!() |> Keyword.delete(:runner_reach)

    case Keyword.get(opts, :view, :full) do
      view when view in [:full, :summary] -> {:ok, Keyword.delete(opts, :view), view}
      _ -> {:error, :invalid_view}
    end
  end

  defp facade_opts(opts), do: Keyword.put(opts, :view, :full)

  defp project(job, opts, view), do: job |> job(opts) |> GenAgentServer.JobView.apply(view)

  # One reach lookup for a whole list's lineage checks (plain runner only).
  defp with_reach(opts) do
    if opts[:actor] == :runner and is_nil(opts[:scope]),
      do: Keyword.put(opts, :runner_reach, GenAgentServer.runner_reach(server: server(opts))),
      else: opts
  end

  defp server(opts), do: Keyword.get(opts, :server, GenAgentServer)

  # A runner sees a job's labels only if its agent had runner_access when
  # the job was submitted, a scoped principal only on its own jobs, so
  # neither learns labels it could not read. Jobs from before job labels
  # have none to show.
  defp runner_labels(entry, job, opts) do
    visible_opts = [scope: opts[:scope], actor: :runner, server: server(opts)]

    if GenAgentServer.job_labels_visible?(job["id"], visible_opts),
      do: Map.put(entry, "labels", job["labels"] || %{}),
      else: Map.delete(entry, "labels")
  end

  # Runners get full details of runner-created jobs; a scoped principal only
  # of the jobs it created.
  defp full_details?(job, opts) do
    server = server(opts)

    case opts[:scope] do
      # Jobs of scoped principals are recorded as runner jobs, but the
      # plain runner token sees them as metadata only.
      nil ->
        GenAgentServer.job_created_by(job["id"], server: server) == :runner and
          is_nil(GenAgentServer.job_private(job["id"], :principal, server: server))

      scope ->
        GenAgentServer.job_private(job["id"], :principal, server: server) == scope.name
    end
  end

  # A runner's own job may descend from jobs a runner cannot see: such a link
  # reads as nil rather than naming the hidden job.
  defp runner_lineage(job, opts, visible_lineage \\ nil) do
    Enum.reduce(~w(parent_job root_job), job, fn key, job ->
      case job[key] do
        id when is_binary(id) ->
          hidden? =
            if visible_lineage,
              do: not MapSet.member?(visible_lineage, id),
              else: lineage_hidden?(id, opts)

          if hidden?, do: Map.put(job, key, nil), else: job

        _ ->
          job
      end
    end)
  end

  defp lineage_hidden?(id, opts) do
    case opts[:scope] do
      nil ->
        GenAgentServer.job_hidden_from_runners?(id,
          server: server(opts),
          runner_reach: opts[:runner_reach]
        )

      scope ->
        not GenAgentServer.job_visible_to_scope?(id, scope, server: server(opts))
    end
  end

  # Only errors the server produced may name an option, and only a name it
  # took from the runner's request or the schema: those arrive wrapped as
  # `{:server_error, reason}` (see `GenAgentServer.Backends.validate/3`).
  # Everything a backend returned, tagged `{:backend_error, _}` or inside
  # `:backend_start_failed`, and anything unrecognized, maps to a generic code.
  @safe_tags [
    :unknown_backend,
    :unknown_persona,
    :unknown_agent,
    :unknown_job,
    :admin_only,
    :runner_forbidden_options,
    :runner_options_without_schema,
    :queue_full,
    :hooks_not_enabled,
    :delivery_failed,
    :inbox_full,
    :message_too_large,
    :invalid_message,
    :message_agent_not_running,
    :unknown_task,
    :invalid_task,
    :task_store_failed,
    :invalid_labels,
    :invalid_parent_job,
    :scope_unsupported,
    :delegation_limit
  ]
  @safe_atoms [
    :runner_persona_required,
    :runner_backend_override,
    :invalid_event,
    :invalid_wait_ids,
    :invalid_wait_mode,
    :invalid_wait_timeout,
    :tasks_disabled,
    :task_closed,
    :server_unavailable,
    :job_store_unavailable
  ]

  # Default deny: the runner formatter renders only `{:runner_safe, code,
  # names}`, built by `runner_safe/1` from errors the server itself detected
  # (never from backend-originated terms, which arrive as `{:backend_error,
  # _}` or `{:backend_start_failed, _}` and become a fixed generic code).

  defp runner_safe({:server_error, {tag, _} = inner})
       when tag in [:unknown_option, :reserved_option],
       do: {:runner_safe, :server, inner}

  defp runner_safe({:server_error, {:invalid_option, k, _value}}),
    do: {:runner_safe, :invalid_option, PublicError.label(k)}

  defp runner_safe({:backend_error, _}), do: {:runner_safe, :invalid_options, nil}
  defp runner_safe({:backend_start_failed, _}), do: {:runner_safe, :backend_start_failed, nil}
  defp runner_safe(r) when r in @safe_atoms, do: {:runner_safe, :server, r}

  defp runner_safe(r) when is_tuple(r) and tuple_size(r) > 0 do
    if elem(r, 0) in @safe_tags,
      do: {:runner_safe, :server, r},
      else: {:runner_safe, :request_failed, nil}
  end

  defp runner_safe(_), do: {:runner_safe, :request_failed, nil}

  defp render_safe({:runner_safe, :server, err}), do: describe(err)

  defp render_safe({:runner_safe, :invalid_option, name}),
    do: "invalid value for option #{inspect(name)} (see options_reference)"

  defp render_safe({:runner_safe, :invalid_options, _}),
    do: "the backend rejected the options (invalid_options)"

  defp render_safe({:runner_safe, :backend_start_failed, _}),
    do: "agent could not be started (backend_start_failed)"

  defp render_safe({:runner_safe, :request_failed, _}), do: "request failed (request_failed)"

  defp describe({:admin_only, tool}),
    do: "#{tool} requires the admin token; this client has runner access"

  defp describe({:scope_unsupported, tool}),
    do: "#{tool} is not available to scoped principals yet (scope_unsupported)"

  defp describe({:runner_forbidden_options, keys}),
    do:
      "option(s) #{labels(keys)} cannot be set with runner access: only options the backend " <>
        "describes and does not mark sensitive, internal or secret are allowed, never env, watchdog_ms, hooks or Claude's mode " <>
        "(see options_reference)"

  defp describe({:runner_options_without_schema, keys}),
    do:
      "option(s) #{labels(keys)} cannot be set with runner access: this backend has no option schema, " <>
        "so runners cannot override any option"

  defp describe(:runner_persona_required),
    do: "runner access requires an existing persona; name one (see persona_list)"

  defp describe(:runner_backend_override),
    do: "runner access cannot override the backend; the persona's backend is used"

  defp describe({:unknown_option, k}),
    do: "unknown option #{inspect(PublicError.label(k))} for this backend (see options_reference)"

  defp describe({:invalid_option, k, _value}),
    do: "invalid value for option #{PublicError.label(k)} (see options_reference)"

  defp describe({:redacted_option_without_value, key}),
    do: "option #{inspect(PublicError.label(key))} has no stored value to keep"

  defp describe({:reserved_option, k}),
    do: "option #{inspect(PublicError.label(k))} is managed by the server and cannot be set"

  defp describe({:unknown_backend, b, known}),
    do: "unknown backend #{inspect(PublicError.label(b))}; available: #{Enum.join(known, ", ")}"

  defp describe({:invalid_descendant, name, reason}),
    do:
      "this change would break persona #{inspect(PublicError.label(name))}, which extends it: #{describe(reason)}"

  defp describe(reason), do: PublicError.describe(reason)

  defp labels(keys), do: Enum.map_join(keys, ", ", &inspect(PublicError.label(&1)))
end
