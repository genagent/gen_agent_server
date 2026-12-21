defmodule GenAgentServer.Store.Writer do
  @moduledoc false
  use GenServer, shutdown: 30_000
  require Logger

  # The writer outlives Manager. A replacement Manager loads behind any
  # snapshots the previous one queued.
  def start_link(opts) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> :ignore
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts)
    end
  end

  def load(nil), do: {:ok, %{}}
  def load(name), do: GenServer.call(name, :load, :infinity)

  def save_at_boot(nil, _snapshot), do: :ok

  def save_at_boot(name, snapshot),
    do: GenServer.call(name, {:save, snapshot}, :infinity)

  def save(name, snapshot, notify \\ nil),
    do: GenServer.cast(name, {:save, snapshot, notify})

  def reply_after_saves(name, notify), do: GenServer.cast(name, {:saved, notify})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {mod, args} = Keyword.fetch!(opts, :store)

    with {:ok, ref} <- mod.init(args),
         {:ok, saved} <- mod.load(ref),
         true <- valid_snapshot?(saved) do
      {:ok, {{mod, ref}, {:initial, saved}}}
    else
      false -> {:stop, :invalid_agent_store_snapshot}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp valid_snapshot?(saved) when is_map(saved) do
    Enum.all?(["personas", "agents", "agent_incarnations"], &is_map(saved[&1] || %{})) and
      is_list(saved["deleted_agent_seeds"] || [])
  end

  defp valid_snapshot?(_saved), do: false

  @impl true
  def code_change(_old, {mod, _} = store, _extra) when is_atom(mod), do: {:ok, {store, nil}}
  def code_change(_old, state, _extra), do: {:ok, state}

  @impl true
  def handle_call(message, from, {mod, _} = store) when is_atom(mod),
    do: handle_call(message, from, {store, nil})

  def handle_call(:load, _from, {store, {:initial, saved}}),
    do: {:reply, {:ok, saved}, {store, nil}}

  def handle_call(:load, _from, {{mod, ref}, nil} = state), do: {:reply, mod.load(ref), state}

  def handle_call({:save, snapshot}, _from, {store, _} = state),
    do: {:reply, persist(store, snapshot), state}

  @impl true
  def handle_cast(message, {mod, _} = store) when is_atom(mod),
    do: handle_cast(message, {store, nil})

  def handle_cast({:save, snapshot, notify}, {store, _} = state) do
    result = persist(store, snapshot)
    if notify, do: send_result(notify, result)
    {:noreply, state}
  end

  def handle_cast({:saved, notify}, store) do
    send_result(notify, :ok)
    {:noreply, store}
  end

  @impl true
  def handle_info({:EXIT, _pid, :normal}, store), do: {:noreply, store}
  def handle_info({:EXIT, _pid, reason}, store), do: {:stop, reason, store}

  defp send_result({pid, {:reply, from, reply, kind}}, result) do
    if from, do: GenServer.reply(from, persistence_reply(result, reply))

    if kind == :retirement and result != :ok do
      send(pid, {:agent_store_saved, :retirement_failed, result})
    end
  end

  defp send_result({pid, {:session_reply, name, tag, from, reply}}, result) do
    if from, do: GenServer.reply(from, persistence_reply(result, reply))
    send(pid, {:agent_store_saved, {:session, name, tag}, result})
  end

  defp send_result({pid, tag}, result), do: send(pid, {:agent_store_saved, tag, result})

  def persistence_reply(:ok, reply), do: reply

  def persistence_reply({:error, reason}, reply) do
    result =
      case reply do
        :ok -> :ok
        {:ok, value} -> value
      end

    warning = "change applied but not persisted: #{GenAgentServer.PublicError.describe(reason)}"
    {:ok, result, [persisted: false, warning: warning]}
  end

  def persist({mod, ref}, snapshot) do
    case mod.save(ref, snapshot) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.error(
          "gen_agent_server: store save failed: #{GenAgentServer.PublicError.describe(reason)}"
        )

        error
    end
  end
end
