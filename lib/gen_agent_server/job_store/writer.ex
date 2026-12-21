defmodule GenAgentServer.JobStore.Writer do
  @moduledoc false
  use GenServer, shutdown: 30_000
  require Logger

  alias GenAgentServer.JobStore

  # Supervised immediately before Jobs. A reload queues behind all writes
  # from its previous incarnation, even if Jobs was killed mid-turn.
  # The in-memory default needs neither a process nor copies of job results.
  def start_link(opts) do
    if opts[:name], do: GenServer.start_link(__MODULE__, opts, name: opts[:name]), else: :ignore
  end

  # A timed-out call leaves its load in the mailbox. Retrying behind it can
  # keep Jobs restarting indefinitely even when every load succeeds.
  def load(nil), do: JobStore.Memory.load(nil)
  def load(name), do: GenServer.call(name, :load, :infinity)

  @healthy %{"kind" => "memory", "ok" => true, "failures" => 0, "last_error_at" => nil}
  def health(nil), do: Map.put(@healthy, "queue", 0)

  def health(name) do
    {:message_queue_len, queue} = Process.info(Process.whereis(name), :message_queue_len)
    Map.put(:ets.lookup_element(name, :health, 2), "queue", queue)
  end

  def put(nil, _, _), do: :ok
  def put(name, job, priv), do: GenServer.cast(name, {:put, record(job, priv)})

  # An acknowledged write, handed off: once the record is written (and, when
  # the store supports it, synced to disk), after every write queued before
  # it, the writer sends `{:job_store_ack, tag, :ok | :error}` to `reply_to`.
  # The caller never waits in a call, so it stays free to serve others.
  def put_ack(name, job, priv, reply_to, tag),
    do: GenServer.cast(name, {:put_ack, record(job, priv), reply_to, tag})

  @doc false
  # The table where the writer and an acceptance's deadline race to decide it.
  def claims(name), do: :"#{name}.claims"

  @doc false
  # An acceptance the writer decides (#209). Jobs hands over the job, the
  # caller's `from`, its row and its deadline, and starts a deadline process
  # (`arbiter`). Whichever claims the submission first in the claims table answers
  # the caller: the writer, once the record is written (`{:ok, id}`, after
  # putting the row in Jobs' table and telling Jobs), or the arbiter at the
  # deadline (`job_store_unavailable`). A record whose acceptance was refused
  # is deleted before the writer takes its next message, so neither a reload
  # nor a restarted Jobs ever sees it. Nothing here waits on Jobs' mailbox.
  def accept(name, %{job: job, priv: priv} = acceptance),
    do: GenServer.cast(name, {:accept, record(job, priv), acceptance})

  @doc false
  # The deadline side of an acceptance: a process of its own, so neither a
  # busy Jobs nor a stalled store delays the caller's refusal.
  # `claims` is the claims table by id, taken when Jobs started.
  def start_arbiter(claims, id, from, {jobs, job_table}, wait) do
    claim_ref = {job_table, make_ref()}

    arbiter =
      spawn(fn ->
        receive do
          :done -> forget_claim(claims, claim_ref)
        after
          wait ->
            if claim(claims, claim_ref, :deadline) do
              GenServer.reply(from, {:error, :job_store_unavailable})
              send(jobs, {:accept_refused, id})

              # A replacement scheduler may already have loaded before this
              # deadline fired. Retire any claim it could not have seen.
              if job_table_gone?(job_table), do: forget_claim(claims, claim_ref)
            else
              # The writer won; it is telling Jobs and the caller.
              forget_claim(claims, claim_ref)
            end
        end
      end)

    {arbiter, claim_ref}
  end

  # A claims table gone with its writer refuses: the caller hears nothing
  # else, and the restarted writer and Jobs start clean.
  defp claim(claims, claim_ref, who) do
    :ets.insert_new(claims, {claim_ref, who})
  rescue
    ArgumentError -> who == :deadline
  end

  defp forget_claim(claims, claim_ref) do
    :ets.delete(claims, claim_ref)
  rescue
    ArgumentError -> true
  end

  defp job_table_gone?(table), do: :ets.info(table, :owner) == :undefined

  defp record(job, priv) do
    %{
      "job" => job,
      "created_by" => Atom.to_string(priv.created_by),
      "error_code" => priv[:error_code],
      "incarnation" => priv.incarnation,
      "revision" => priv.revision,
      "target_ephemeral" => priv.target_ephemeral,
      "task" => priv.task,
      "task_id" => priv[:task_id],
      "principal" => priv[:principal],
      "runner_labels" => priv[:runner_labels] == true
    }
  end

  def sweep(nil, _, _), do: :ok

  def sweep(name, ids, live) do
    if ids != [], do: GenServer.cast(name, {:delete, ids})
    GenServer.cast(name, {:compact, live})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {mod, args} = opts[:store]

    kind = if mod == JobStore.File, do: "file", else: "custom"

    table = :ets.new(opts[:name], [:named_table, :protected])
    :ets.new(claims(opts[:name]), [:named_table, :public, :set])

    :ets.insert(table, {:health, %{@healthy | "kind" => kind}})

    case mod.init(args) do
      {:ok, ref} ->
        durable = if function_exported?(mod, :put_durable, 2), do: :put_durable, else: :put

        durable_delete =
          if function_exported?(mod, :delete_durable, 2), do: :delete_durable, else: :delete

        {:ok,
         %{
           mod: mod,
           ref: ref,
           table: table,
           claims: claims(opts[:name]),
           lines: 0,
           durable: durable,
           durable_delete: durable_delete
         }}

      {:error, reason} ->
        {:stop, {:job_store_init_failed, reason}}
    end
  end

  @impl true
  def handle_call(:load, _from, s) do
    for {{job_table, _} = claim_ref, _winner} <- :ets.tab2list(s.claims),
        job_table_gone?(job_table),
        do: forget_claim(s.claims, claim_ref)

    case s.mod.load(s.ref) do
      {:ok, rows} -> {:reply, {:ok, rows}, %{s | lines: length(rows)}}
      {:error, _} = error -> {:reply, error, s}
    end
  end

  @impl true
  def handle_cast({:compact, live}, %{mod: JobStore.File, lines: lines} = s)
      when lines > 2 * live do
    case attempt(fn -> JobStore.File.load(s.ref) end) do
      {:ok, rows} -> {:noreply, %{s | lines: length(rows)}}
      _ -> {:noreply, failed(s)}
    end
  end

  def handle_cast({:compact, _}, s), do: {:noreply, s}

  def handle_cast({:put_ack, record, reply_to, tag}, s) do
    {result, s} = write(s, s.durable, record)
    send(reply_to, {:job_store_ack, tag, result})
    {:noreply, s}
  end

  def handle_cast({:accept, record, a}, s) do
    if :ets.member(s.claims, a.claim) or job_table_gone?(a.table) do
      # The deadline answered first or the scheduler has already exited.
      forget_claim(s.claims, a.claim)
      {:noreply, s}
    else
      {result, s} = write(s, s.durable, record)
      {:noreply, decide(s, result, a)}
    end
  end

  def handle_cast({op, value}, s) when op in [:put, :delete] do
    {_, s} = write(s, op, value)
    {:noreply, s}
  end

  defp decide(s, result, a) do
    cond do
      not claim(s.claims, a.claim, :writer) ->
        # The deadline answered first: the record must not stay.
        forget_claim(s.claims, a.claim)
        delete(s, a.id)

      result == :ok and put_row(a) ->
        # Jobs hears before the caller, so the caller's next call into Jobs
        # finds the job accepted.
        send(a.jobs, {:accepted, a.id})
        GenServer.reply(a.from, {:ok, a.id})
        send(a.arbiter, :done)
        s

      true ->
        # A failed write, or Jobs gone (its table with it, and its caller has
        # an exit): refused, and the record deleted.
        GenServer.reply(a.from, {:error, :job_store_unavailable})
        send(a.jobs, {:accept_refused, a.id})
        send(a.arbiter, :done)
        delete(s, a.id)
    end
  end

  # The row goes into Jobs' table before the caller hears, so a read right
  # after `{:ok, id}` finds it. The table lives as long as that Jobs.
  defp put_row(a) do
    :ets.insert(a.table, a.row)
  rescue
    ArgumentError -> false
  end

  # The record of a refused acceptance. Its caller was told the job did not
  # run, so the delete is synced (where the store can), and tried once more
  # if it fails; a failure shows in health, and a record left behind comes
  # back as `lost` on reload.
  defp delete(s, id) do
    case write(s, s.durable_delete, [id]) do
      {:ok, s} -> s
      {:error, s} -> s |> write(s.durable_delete, [id]) |> elem(1)
    end
  end

  defp write(s, op, value) do
    case attempt(fn -> apply(s.mod, op, [s.ref, value]) end) do
      :ok ->
        health = :ets.lookup_element(s.table, :health, 2)
        unless health["ok"], do: :ets.insert(s.table, {:health, %{health | "ok" => true}})
        {:ok, %{s | lines: s.lines + 1}}

      _ ->
        {:error, failed(s)}
    end
  end

  defp attempt(fun) do
    fun.()
  catch
    _, _ -> :error
  end

  defp failed(s) do
    health = :ets.lookup_element(s.table, :health, 2)

    if health["ok"],
      do:
        Logger.warning(
          "gen_agent_server: job store write failed, retained outcomes may be incomplete"
        )

    :ets.insert(
      s.table,
      {:health,
       %{
         health
         | "ok" => false,
           "failures" => health["failures"] + 1,
           "last_error_at" => DateTime.to_iso8601(DateTime.utc_now())
       }}
    )

    s
  end
end
