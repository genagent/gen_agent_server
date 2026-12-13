defmodule GenAgentServer.Monitor do
  @moduledoc false

  @backend_limit 20
  @backend_name_bytes 64
  @batch_size 128

  # Runs in Jobs so the protected table, targets and scheduler state are read
  # at one mailbox turn. ETS only copies the fields used by this projection.
  def snapshot(s, role, limit, terminal) do
    now = System.monotonic_time()
    counts = Map.new(["running", "queued" | terminal], &{&1, 0})
    initial = {counts, nil, :gb_sets.empty()}

    {counts, oldest, sample} =
      s.table
      |> :ets.select(match_spec(role), @batch_size)
      |> collect(initial, s.targets, role, limit)

    loads = if role == :admin, do: Enum.frequencies(Map.values(s.inflight)), else: %{}

    result = %{
      "scope" => Atom.to_string(role),
      "running" => counts["running"],
      "queued" => counts["queued"],
      "oldest_queue_age_ms" => age(oldest, now),
      "active_jobs" => Enum.map(:gb_sets.to_list(sample), &active_job(&1, now, s, role, loads)),
      "omitted_active_jobs" => counts["running"] + counts["queued"] - :gb_sets.size(sample),
      "retained_terminal" => Map.take(counts, terminal)
    }

    if role == :admin do
      result
      |> Map.put("capacity", capacity(s, loads))
      |> Map.put("job_store", GenAgentServer.JobStore.Writer.health(s.writer))
    else
      result
    end
  end

  defp match_spec(role) do
    job = %{"status" => :"$2", "agent" => :"$3", "progress" => %{"events" => :"$4"}}
    priv = %{submitted: :"$5", dispatched: :"$6", incarnation: :"$7"}
    priv = if role == :runner, do: Map.put(priv, :created_by, :runner), else: priv

    for {fields, last, ephemeral} <- [
          {%{last_event: :"$8", target_ephemeral: :"$9"}, :"$8", :"$9"},
          {%{last_event: :"$8"}, :"$8", false},
          {%{}, nil, false}
        ] do
      {{:"$1", job, Map.merge(priv, fields)}, [],
       [{{:"$5", :"$1", :"$2", :"$3", :"$4", :"$6", :"$7", last, ephemeral}}]}
    end
  end

  defp collect(:"$end_of_table", acc, _targets, _role, _limit), do: acc

  defp collect({rows, continuation}, acc, targets, role, limit) do
    acc =
      Enum.reduce(rows, acc, fn {submitted, _, status, agent, _, _, incarnation, _, ephemeral} =
                                  row,
                                {counts, oldest, sample} = acc ->
        if is_map_key(counts, status) and
             visible?(role, status, targets[agent], incarnation, ephemeral) do
          counts = Map.update!(counts, status, &(&1 + 1))
          oldest = if status == "queued", do: min(oldest || submitted, submitted), else: oldest

          sample =
            if status in ["queued", "running"],
              do: keep_smallest(sample, row, limit),
              else: sample

          {counts, oldest, sample}
        else
          acc
        end
      end)

    collect(:ets.select(continuation), acc, targets, role, limit)
  end

  defp visible?(:admin, _status, _target, _incarnation, _ephemeral), do: true

  defp visible?(:runner, status, nil, _incarnation, ephemeral),
    do: ephemeral == true and status not in ["queued", "running"]

  # The scheduler holds queued jobs across a restart. Process liveness
  # describes availability, while the grant follows the target incarnation.
  defp visible?(:runner, _status, target, incarnation, _ephemeral),
    do: match?(%{runner_access: true, incarnation: ^incarnation}, target)

  defp active_job(
         {submitted, id, status, agent, events, dispatched, incarnation, last, _ephemeral},
         now,
         s,
         role,
         loads
       ) do
    job = %{
      "id" => id,
      "status" => status,
      "elapsed_ms" => age(submitted, now),
      "queue_ms" => age(submitted, dispatched || now),
      "event_count" => events,
      "last_event_age_ms" => age(last, now)
    }

    case {status, role} do
      {"queued", :admin} ->
        target = s.targets[agent]
        target = if match?(%{incarnation: ^incarnation}, target), do: target

        job
        |> Map.put("queue_reason", queue_reason(s, agent, target, loads))
        |> Map.put("backend", backend_name(target[:backend]))

      {"queued", :runner} ->
        job

      {"running", _} ->
        activity = if events == 0, do: "waiting_for_first_event", else: "observed_activity"
        job = Map.put(job, "activity", activity)
        if role == :admin, do: Map.put(job, "backend", backend_name(s.inflight[id])), else: job
    end
  end

  defp queue_reason(s, agent, target, loads) do
    case target do
      %{pid: pid, backend: backend} when is_pid(pid) ->
        cond do
          not Process.alive?(pid) -> "unavailable"
          MapSet.member?(s.busy, agent) -> "agent_busy"
          saturated?(s.limit, map_size(s.inflight)) -> "global_limit"
          saturated?(s.backend_limits[backend], Map.get(loads, backend, 0)) -> "backend_saturated"
          true -> nil
        end

      _ ->
        "unavailable"
    end
  end

  defp capacity(s, loads) do
    # Prefer saturated backends. Skip names that cannot fit rather than
    # truncating them into potentially ambiguous identifiers.
    names =
      Stream.concat(
        Map.keys(s.backend_limits),
        loads
        |> Stream.reject(fn {name, _} -> is_map_key(s.backend_limits, name) end)
        |> Stream.map(&elem(&1, 0))
      )

    {total, sample} =
      Enum.reduce(names, {0, :gb_sets.empty()}, fn name, {total, sample} ->
        sample =
          if backend_name(name) do
            running = Map.get(loads, name, 0)
            limit = s.backend_limits[name]
            saturated = saturated?(limit, running)
            entry = {not saturated, name, running, limit}
            keep_smallest(sample, entry, @backend_limit)
          else
            sample
          end

        {total + 1, sample}
      end)

    %{
      "max_concurrent" => json_limit(s.limit),
      "max_pending" => json_limit(s.max_pending),
      "backends" =>
        for {available, name, running, limit} <- :gb_sets.to_list(sample) do
          %{
            "backend" => name,
            "running" => running,
            "max_concurrent" => json_limit(limit),
            "saturated" => not available
          }
        end,
      "omitted_backends" => total - :gb_sets.size(sample)
    }
  end

  defp keep_smallest(set, entry, limit) do
    cond do
      :gb_sets.size(set) < limit -> :gb_sets.add(entry, set)
      entry < :gb_sets.largest(set) -> :gb_sets.add(entry, elem(:gb_sets.take_largest(set), 1))
      true -> set
    end
  end

  defp backend_name(name) when is_binary(name) and byte_size(name) <= @backend_name_bytes do
    if String.valid?(name), do: name
  end

  defp backend_name(_name), do: nil

  defp saturated?(limit, running), do: is_number(limit) and running >= limit
  defp json_limit(limit) when is_number(limit), do: limit
  defp json_limit(_), do: nil

  defp age(nil, _now), do: nil

  defp age(timestamp, now),
    do: System.convert_time_unit(max(now - timestamp, 0), :native, :millisecond)
end
