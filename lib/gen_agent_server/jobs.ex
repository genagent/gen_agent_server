defmodule GenAgentServer.Jobs do
  @moduledoc false
  # Invocation lifecycle on top of GenAgent.Client.submit_with_completion/4.
  #
  #   queued -> running -> completed | failed | cancelled | interrupted
  #
  # Jobs live in a protected ETS table: reads never consume results. Terminal
  # jobs expire after :job_ttl_ms. Waiters block until a job finishes or their
  # timeout passes, then get the job as it stands. Stream events update
  # progress (event count, tool calls, last activity). Jobs are not persisted.
  use GenServer

  alias GenAgent.Client

  @terminal ~w(completed failed cancelled interrupted)
  @sweep_ms 30_000

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))

  def table(name), do: :"#{name}.table"

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    table = :ets.new(table(name), [:named_table, :set, :protected, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)

    {:ok,
     %{
       table: table,
       manager: Keyword.fetch!(opts, :manager),
       ttl: Keyword.get(opts, :job_ttl_ms, 3_600_000),
       max_jobs: Keyword.get(opts, :max_jobs, 1_000),
       refs: %{},
       monitors: %{},
       waiters: %{}
     }}
  end

  # ------------------------------------------------------------------ calls
  @impl true
  def handle_call({:submit, agent, prompt, meta}, _from, s) do
    case GenServer.call(s.manager, {:whereis, agent}) do
      nil ->
        {:reply, {:error, {:unknown_agent, agent}}, s}

      pid ->
        mon = Process.monitor(pid)
        {:submitted, ref} = Client.submit_with_completion(pid, prompt, self(), stream_to: self())
        id = "job_" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))

        job = %{
          "id" => id,
          "agent" => agent,
          "status" => "queued",
          "prompt" => preview(prompt),
          "ephemeral" => meta[:ephemeral] == true,
          "label" => meta[:label],
          "submitted_at" => now(),
          "started_at" => nil,
          "finished_at" => nil,
          "progress" => %{"events" => 0, "tool_calls" => 0, "last_activity" => nil},
          "result" => nil,
          "error" => nil
        }

        :ets.insert(s.table, {id, job, %{ref: ref, pid: pid, mon: mon}})

        {:reply, {:ok, id},
         %{s | refs: Map.put(s.refs, ref, id), monitors: Map.put(s.monitors, mon, id)}}
    end
  end

  def handle_call({:await, id, timeout}, from, s) do
    case lookup(s, id) do
      nil ->
        {:reply, {:error, {:unknown_job, id}}, s}

      %{"status" => st} = job when st in @terminal ->
        {:reply, {:ok, job}, s}

      _job ->
        timer = Process.send_after(self(), {:await_timeout, id, from}, timeout)

        {:noreply,
         %{s | waiters: Map.update(s.waiters, id, [{from, timer}], &[{from, timer} | &1])}}
    end
  end

  def handle_call({:cancel, id}, _from, s) do
    case :ets.lookup(s.table, id) do
      [] ->
        {:reply, {:error, {:unknown_job, id}}, s}

      [{_, %{"status" => st} = job, _}] when st in @terminal ->
        {:reply, {:ok, job}, s}

      [{_, job, %{ref: ref, pid: pid}}] ->
        # A queued tell is removed; the in-flight one is interrupted. The
        # completion message settles the job's final status either way.
        result =
          case safe(fn -> Client.cancel_request(pid, ref) end) do
            {:ok, :cancelled} ->
              {:ok, finish(s, id, "cancelled", nil, "cancelled")}

            {:error, :current} ->
              safe(fn -> Client.interrupt_request(pid, ref) end)
              {:ok, Map.put(job, "status", "cancelling")}

            other ->
              {:ok, Map.put(job, "cancel_result", inspect(other))}
          end

        {:reply, result, s}
    end
  end

  # --------------------------------------------------------------- messages
  @impl true
  def handle_info({:gen_agent, :admission, _name, ref, :ok}, s),
    do: {:noreply, s |> touch(ref, & &1)}

  def handle_info({:gen_agent, :admission, _name, ref, {:error, reason}}, s),
    do: {:noreply, settle(s, ref, "failed", nil, {:rejected, reason})}

  def handle_info({:gen_agent, :event, _name, ref, event}, s) do
    {:noreply, touch(s, ref, fn job -> progress(job, event) end)}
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
    status =
      case reason do
        :interrupted -> "interrupted"
        :cancelled -> "cancelled"
        _ -> "failed"
      end

    {:noreply, settle(s, ref, status, nil, reason)}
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

  def handle_info({:await_timeout, id, from}, s) do
    {mine, rest} = Enum.split_with(Map.get(s.waiters, id, []), fn {f, _} -> f == from end)
    if mine != [], do: GenServer.reply(from, {:ok, lookup(s, id)})
    {:noreply, %{s | waiters: Map.put(s.waiters, id, rest)}}
  end

  def handle_info(:sweep, s) do
    cutoff = now_ms() - s.ttl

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

    Enum.each(expired ++ oldest, &:ets.delete(s.table, &1))

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  # ----------------------------------------------------------------- helpers
  defp lookup(s, id) do
    case :ets.lookup(s.table, id) do
      [{_, job, _}] -> job
      [] -> nil
    end
  end

  defp touch(s, ref, fun) do
    with id when is_binary(id) <- s.refs[ref],
         [{_, job, priv}] <- :ets.lookup(s.table, id),
         false <- job["status"] in @terminal do
      job = fun.(job)
      :ets.insert(s.table, {id, job, priv})
    end

    s
  end

  defp progress(job, event) do
    job =
      if job["status"] == "queued",
        do: %{job | "status" => "running", "started_at" => now()},
        else: job

    kind = Map.get(event, :kind)
    p = job["progress"]
    p = %{p | "events" => p["events"] + 1}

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
    do: to_string(data[:name] || data["name"] || data[:tool] || data["tool"] || "?")

  defp tool_name(_), do: "?"

  defp settle(s, ref, status, result, error) do
    case Map.pop(s.refs, ref) do
      {nil, _} ->
        s

      {id, refs} ->
        job = finish(s, id, status, result, error)
        [{_, _, %{mon: mon}}] = :ets.lookup(s.table, id)
        Process.demonitor(mon, [:flush])
        {waiters, rest} = Map.pop(s.waiters, id, [])

        Enum.each(waiters, fn {from, timer} ->
          Process.cancel_timer(timer)
          GenServer.reply(from, {:ok, job})
        end)

        if job["ephemeral"],
          do: spawn(fn -> GenServer.call(s.manager, {:agent_stop, job["agent"]}) end)

        %{s | refs: refs, waiters: rest, monitors: Map.delete(s.monitors, mon)}
    end
  end

  defp finish(s, id, status, result, error) do
    [{_, job, priv}] = :ets.lookup(s.table, id)

    job = %{
      job
      | "status" => status,
        "result" => result,
        "finished_at" => now(),
        "error" => error && if(is_binary(error), do: error, else: inspect(error))
    }

    :ets.insert(s.table, {id, job, priv})
    job
  end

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

  defp preview(p) when byte_size(p) > 200, do: binary_part(p, 0, 200) <> "…"
  defp preview(p), do: p

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp now_ms, do: System.system_time(:millisecond)
  defp to_ms(iso), do: iso |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)
end
