defmodule AgentBank.Agent do
  @moduledoc """
  One bank agent: a FIFO queue of prompts, one turn at a time.

  A turn is dispatched only when the previous one has settled and the
  backend is ready. While a turn runs the agent tails the transcript from
  the offset taken at dispatch and settles the turn on its closing record,
  on CLI exit (after a short drain), or on the turn timeout.
  """
  use GenServer, restart: :temporary
  require Logger

  alias AgentBank.{Store, Transcript}

  @tick_ms 50
  @drain_ms 2_000
  @interrupt_grace_ms 5_000

  ## API

  def start_link(spec) do
    name = {:via, Registry, {AgentBank.Registry, {:agent, spec.name}, spec.incarnation}}
    GenServer.start_link(__MODULE__, spec, name: name)
  end

  @doc "The live agent named `name` and its incarnation, or nil."
  def lookup(name) do
    case Registry.lookup(AgentBank.Registry, {:agent, name}) do
      [{pid, inc}] -> {pid, inc}
      [] -> nil
    end
  end

  def whereis(name), do: with({pid, _} <- lookup(name), do: pid)
  def incarnation(name), do: with({_, inc} <- lookup(name), do: inc)

  def enqueue(pid, rec), do: GenServer.call(pid, {:enqueue, rec})
  def enqueue_async(pid, rec), do: GenServer.cast(pid, {:enqueue, rec})
  def status(pid), do: GenServer.call(pid, :status)
  def set(pid, model, effort), do: GenServer.call(pid, {:set, model, effort}, 60_000)
  def respond(pid, rid, decision), do: GenServer.call(pid, {:respond, rid, decision})
  def kill_cli(pid), do: GenServer.call(pid, :kill_cli)
  def stop(pid), do: GenServer.call(pid, :stop, 30_000)

  ## Server

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)
    token = Store.issue_token(spec.name, :agent)
    hook_token = Store.issue_token(spec.name, :hook)
    mod = AgentBank.Backend.module(spec.backend)

    ctx = %{
      name: spec.name,
      incarnation: spec.incarnation,
      token: token,
      hook_token: hook_token,
      socket: AgentBank.Socket.path(),
      client: AgentBank.Backend.client(),
      agent: self()
    }

    case mod.init(spec, ctx) do
      {:ok, bst} ->
        Process.send_after(self(), :tick, @tick_ms)

        {:ok,
         %{
           spec: spec,
           tokens: [token, hook_token],
           mod: mod,
           pending_set: nil,
           bst: bst,
           queue: :queue.new(),
           cur: nil,
           settled: nil,
           state: :idle,
           requests: %{},
           log: []
         }}

      {:error, reason} ->
        Store.revoke_token(token)
        Store.revoke_token(hook_token)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:enqueue, rec}, _from, s) do
    Store.put(rec)
    s = %{s | queue: :queue.in(rec.id, s.queue)}
    {:reply, :ok, maybe_dispatch(s)}
  end

  def handle_call(:status, _from, s), do: {:reply, public(s), s}

  # Applied between turns: at once when idle, else when the turn settles.
  def handle_call({:set, model, effort}, _from, %{cur: nil} = s),
    do: {:reply, :ok, apply_set(s, {model, effort})}

  def handle_call({:set, model, effort}, _from, s) do
    {pm, pe} = s.pending_set || {nil, nil}
    {:reply, :ok, %{s | pending_set: {model || pm, effort || pe}}}
  end

  def handle_call({:respond, rid, decision}, _from, s) do
    case Map.pop(s.requests, rid) do
      {nil, _} ->
        {:reply, {:error, :stale}, s}

      {_req, rest} ->
        case s.mod.respond(s.bst, rid, decision) do
          {:ok, bst} ->
            s = %{s | bst: bst, requests: rest}
            s = if map_size(rest) == 0 and s.cur, do: put_status(s, :running), else: s
            {:reply, :ok, s}

          {:error, reason, bst} ->
            {:reply, {:error, reason}, %{s | bst: bst, requests: rest}}

          {:error, _} = e ->
            {:reply, e, %{s | requests: rest}}
        end
    end
  end

  def handle_call(:kill_cli, _from, s), do: {:reply, :ok, %{s | bst: s.mod.kill(s.bst)}}

  def handle_call(:stop, _from, s) do
    s = deny_all(s)
    s = if s.cur, do: settle(s, :interrupted, :stopped), else: s

    Enum.each(:queue.to_list(s.queue), &finish_unstarted(Store.get(&1), :stopped))

    :ok = s.mod.stop(s.bst)
    Enum.each(s.tokens, &Store.revoke_token/1)
    {:stop, :normal, :ok, %{s | state: :stopped, queue: :queue.new()}}
  end

  @impl true
  def handle_cast({:enqueue, rec}, s) do
    Store.put(rec)
    s = %{s | queue: :queue.in(rec.id, s.queue)}
    {:noreply, maybe_dispatch(s)}
  end

  @impl true
  def handle_info(:tick, s) do
    s = s |> read_transcript() |> check_turn() |> maybe_dispatch()
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, s}
  end

  def handle_info({:bank_hook, conn, ref, event, payload}, s) do
    # Hooks a backend does not take are answered empty at once.
    case s.mod.handle_info({:bank_hook, conn, ref, event, payload}, s.bst) do
      {:ok, bst, events} ->
        {:noreply, apply_events(%{s | bst: bst}, events)}

      :unknown ->
        send(conn, {:bank_reply, ref, ""})
        {:noreply, s}
    end
  end

  def handle_info(msg, s) do
    case s.mod.handle_info(msg, s.bst) do
      {:ok, bst, events} -> {:noreply, apply_events(%{s | bst: bst}, events)}
      :unknown -> {:noreply, s}
    end
  end

  @impl true
  def terminate(_reason, s) do
    _ = deny_all(s)
    Enum.each(s.tokens, &Store.revoke_token/1)
    :ok
  end

  ## Backend events

  defp apply_events(s, events), do: Enum.reduce(events, s, &apply_event(&2, &1))

  defp apply_event(%{cur: nil} = s, {:exited, _}), do: s

  defp apply_event(s, {:exited, info}) do
    log(s, {:exited, info})
    cur = s.cur
    s = %{s | cur: %{cur | exited: info, drain_until: cur.drain_until || now() + @drain_ms}}
    s |> read_transcript() |> check_turn()
  end

  defp apply_event(s, {:transcript, path}) do
    case s.cur do
      %{tail: %{path: nil}} = cur -> %{s | cur: %{cur | tail: Transcript.tail(path, 0)}}
      _ -> s
    end
  end

  defp apply_event(%{cur: nil} = s, {:request, rid, _info}) do
    # No running turn owns it: deny at once.
    %{s | bst: deny(s.mod, s.bst, rid)}
  end

  defp apply_event(s, {:request, rid, info}) do
    req = Map.merge(info, %{id: rid, prompt_id: s.cur.id, at: now()})
    put_status(%{s | requests: Map.put(s.requests, rid, req)}, :awaiting_approval)
  end

  ## Turns

  defp maybe_dispatch(%{cur: nil, pending_set: set} = s) when set != nil,
    do: maybe_dispatch(apply_set(%{s | pending_set: nil}, set))

  defp maybe_dispatch(%{cur: nil, settled: nil} = s) do
    if s.mod.ready?(s.bst), do: dispatch_next(s), else: s
  end

  # The previous turn settled: record when the backend became ready.
  defp maybe_dispatch(%{cur: nil, settled: id} = s) do
    if s.mod.ready?(s.bst) do
      update(id, &Map.put(&1, :ready_at, now()))
      dispatch_next(%{s | settled: nil})
    else
      s
    end
  end

  defp maybe_dispatch(s), do: s

  defp dispatch_next(s) do
    case :queue.out(s.queue) do
      {:empty, _} ->
        %{s | state: :idle}

      {{:value, id}, q} ->
        rec = Store.get(id)
        path = s.mod.transcript(s.bst)
        offset = Transcript.size(path)
        t = now()

        case s.mod.dispatch(s.bst, rec.text) do
          {:ok, bst} ->
            Store.put(%{rec | status: :running, started_at: t, session_id: s.mod.session_id(bst)})

            cur = %{
              id: id,
              turn: Transcript.turn(s.spec.provider, s.mod.closing(bst)),
              tail: Transcript.tail(path, offset),
              started: t,
              deadline: t + Map.get(s.spec, :turn_timeout_ms, 600_000),
              exited: nil,
              drain_until: nil,
              interrupted_at: nil
            }

            %{s | bst: bst, queue: q, cur: cur, state: :running}

          {:error, reason, bst} ->
            finish_unstarted(%{rec | started_at: t}, {:dispatch, reason})
            dispatch_next(%{s | bst: bst, queue: q})
        end
    end
  end

  defp read_transcript(%{cur: nil} = s), do: s

  defp read_transcript(%{cur: cur} = s) do
    cur =
      if cur.tail.path == nil do
        case s.mod.transcript(s.bst) do
          nil -> cur
          path -> %{cur | tail: Transcript.tail(path, 0)}
        end
      else
        cur
      end

    {tail, lines} = Transcript.read(cur.tail)
    events = Enum.flat_map(lines, &Transcript.parse(s.spec.provider, &1))
    turn = Transcript.add(cur.turn, events, now())

    if turn.first_text_at && is_nil(cur.turn.first_text_at) do
      update(cur.id, &Map.put(&1, :first_output_at, turn.first_text_at))
    end

    %{s | cur: %{cur | tail: tail, turn: turn}}
  end

  defp check_turn(%{cur: nil} = s), do: s

  defp check_turn(%{cur: cur} = s) do
    case decide(s, cur, now()) do
      {:settle, outcome, note} -> settle(s, outcome, note)
      {:kill_settle, outcome, note} -> settle(%{s | bst: s.mod.kill(s.bst)}, outcome, note)
      {:interrupt, t} -> %{s | bst: s.mod.interrupt(s.bst), cur: %{cur | interrupted_at: t}}
      :wait -> s
    end
  end

  defp decide(s, cur, t) do
    cond do
      outcome = Transcript.outcome(cur.turn) -> {:settle, outcome, nil}
      cur.exited -> decide_exited(s, cur, t)
      cur.interrupted_at -> decide_interrupted(cur, t)
      t >= cur.deadline -> {:interrupt, t}
      true -> :wait
    end
  end

  # Headless Claude writes no closing record: a clean exit after a final
  # assistant message closes the turn. Other backends wait for theirs until
  # the drain ends.
  defp decide_exited(s, cur, t) do
    cond do
      is_nil(cur.interrupted_at) and settle_on_exit?(s, cur.exited) and
          Transcript.reply(cur.turn) != nil ->
        {:settle, :done, :closed_by_exit}

      t < cur.drain_until ->
        :wait

      cur.interrupted_at ->
        {:settle, :interrupted, :turn_timeout}

      true ->
        {:settle, :failed, {:exited, cur.exited}}
    end
  end

  # The CLI ignored the interrupt: kill it, so the next prompt starts a
  # fresh process (headless) or relaunches the pane (TUI).
  defp decide_interrupted(cur, t) do
    if t >= cur.interrupted_at + @interrupt_grace_ms,
      do: {:kill_settle, :interrupted, :turn_timeout},
      else: :wait
  end

  defp settle(s, outcome, note) do
    cur = s.cur
    s = deny_all(s)
    rec = Store.get(cur.id)
    reply = Transcript.reply(cur.turn)

    rec = %{
      rec
      | status: outcome,
        reply: if(outcome == :done, do: reply, else: nil),
        error: if(outcome == :done, do: nil, else: note || cur.turn.end),
        usage: Transcript.usage(cur.turn),
        end_record: cur.turn.end && elem(cur.turn.end, 0),
        note: note,
        ended_at: now(),
        session_id: s.mod.session_id(s.bst),
        transcript: cur.tail.path
    }

    Store.put(rec)
    deliver_reply(rec)
    %{s | cur: nil, settled: cur.id, state: :idle}
  end

  defp settle_on_exit?(s, info) do
    function_exported?(s.mod, :settle_on_exit?, 2) and s.mod.settle_on_exit?(s.bst, info)
  end

  defp apply_set(s, {model, effort}) do
    {:ok, bst} = s.mod.set(s.bst, model, effort)
    spec = %{s.spec | model: model || s.spec.model, effort: effort || s.spec.effort}
    %{s | bst: bst, spec: spec}
  end

  # A prompt that never ran (dispatch error, agent stopped): same terminal
  # path as a settled turn, so reply_to_me still gets one outcome.
  defp finish_unstarted(nil, _error), do: :ok

  defp finish_unstarted(rec, error) do
    rec = %{rec | status: :failed, error: error, ended_at: now()}
    Store.put(rec)
    deliver_reply(rec)
  end

  # reply_to_me: the reply goes to the sender's queue as a new prompt.
  defp deliver_reply(%{reply_to_me: true, from: from} = rec) when is_binary(from) do
    text =
      if rec.status == :done,
        do: "Reply from #{rec.to} to prompt #{rec.id}:\n\n#{rec.reply}",
        else: "Prompt #{rec.id} to #{rec.to} #{rec.status}: #{inspect(rec.error)}"

    delivery =
      case AgentBank.deliver(from, rec.from_inc, text, rec.to, rec.id) do
        {:ok, id} -> id
        {:error, reason} -> {:dropped, reason}
      end

    update(rec.id, &Map.put(&1, :delivery, delivery))
  end

  defp deliver_reply(_), do: :ok

  defp deny_all(s) do
    bst = Enum.reduce(Map.keys(s.requests), s.bst, &deny(s.mod, &2, &1))
    %{s | bst: bst, requests: %{}}
  end

  defp deny(mod, bst, rid) do
    case mod.respond(bst, rid, :deny) do
      {:ok, bst} -> bst
      {:error, _, bst} -> bst
      {:error, _} -> bst
    end
  end

  defp put_status(%{cur: %{id: id}} = s, status) do
    update(id, &Map.put(&1, :status, status))
    s
  end

  defp put_status(s, _), do: s

  defp update(id, fun) do
    case Store.get(id) do
      nil -> :ok
      rec -> Store.put(fun.(rec))
    end
  end

  defp public(s) do
    %{
      name: s.spec.name,
      provider: s.spec.provider,
      backend: s.spec.backend,
      model: s.spec.model,
      effort: s.spec.effort,
      state: if(map_size(s.requests) > 0, do: :awaiting_approval, else: s.state),
      current: s.cur && s.cur.id,
      session_id: s.mod.session_id(s.bst),
      transcript: s.mod.transcript(s.bst),
      queue: :queue.to_list(s.queue),
      pending_requests: Map.values(s.requests),
      caps: s.spec.caps
    }
  end

  defp log(s, entry) do
    Logger.debug("agent_bank #{s.spec.name}: #{inspect(entry)}")
    s
  end

  defp now, do: System.system_time(:millisecond)
end
