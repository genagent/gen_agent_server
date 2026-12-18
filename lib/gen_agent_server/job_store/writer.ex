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
  # Deletes a refused job's record, queued behind its acceptance write.
  def forget(nil, _id), do: :ok
  def forget(name, id), do: GenServer.cast(name, {:delete, [id]})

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

    :ets.insert(table, {:health, %{@healthy | "kind" => kind}})

    case mod.init(args) do
      {:ok, ref} ->
        durable = if function_exported?(mod, :put_durable, 2), do: :put_durable, else: :put
        {:ok, %{mod: mod, ref: ref, table: table, lines: 0, durable: durable}}

      {:error, reason} ->
        {:stop, {:job_store_init_failed, reason}}
    end
  end

  @impl true
  def handle_call(:load, _from, s) do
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

  def handle_cast({op, value}, s) when op in [:put, :delete] do
    {_, s} = write(s, op, value)
    {:noreply, s}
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
