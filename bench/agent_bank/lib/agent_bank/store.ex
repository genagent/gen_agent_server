defmodule AgentBank.Store do
  @moduledoc """
  Prompt records, their waiters, and agent tokens.

  Records live in a public ETS table so reads never queue behind writes;
  writes and waiters go through this process.
  """
  use GenServer

  @table :agent_bank_prompts
  @terminal [:done, :failed, :interrupted]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "A new prompt id."
  @spec next_id() :: String.t()
  def next_id, do: "p-" <> Integer.to_string(:ets.update_counter(@table, :__seq, 1))

  @doc "Insert or replace a record; wakes waiters when it is terminal."
  @spec put(map()) :: :ok
  def put(%{id: _} = rec), do: GenServer.call(__MODULE__, {:put, rec})

  @doc "Read a record."
  @spec get(String.t()) :: map() | nil
  def get(id) do
    case :ets.lookup(@table, {:prompt, id}) do
      [{_, rec}] -> rec
      [] -> nil
    end
  end

  @doc "All records, oldest first."
  @spec all() :: [map()]
  def all do
    :ets.match_object(@table, {{:prompt, :_}, :_})
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort_by(&seq/1)
  end

  defp seq(%{id: "p-" <> n}), do: String.to_integer(n)

  @doc "Wait up to `timeout` ms for a record to be terminal."
  @spec wait(String.t(), non_neg_integer()) ::
          {:ok, map()} | {:pending, map()} | {:error, :not_found}
  def wait(id, timeout), do: GenServer.call(__MODULE__, {:wait, id, timeout}, timeout + 5_000)

  @doc "Terminal statuses."
  def terminal, do: @terminal

  @doc """
  Issue a token for an agent incarnation. `:agent` tokens go to the agent's
  `bank` MCP server; `:hook` tokens go to its CLI's hook commands.
  """
  @spec issue_token(String.t(), :agent | :hook) :: String.t()
  def issue_token(name, kind) when kind in [:agent, :hook] do
    token = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    :ets.insert(@table, {{:token, token}, {name, kind}})
    token
  end

  @doc "Revoke a token."
  @spec revoke_token(String.t()) :: :ok
  def revoke_token(token) do
    :ets.delete(@table, {:token, token})
    :ok
  end

  @doc "The agent a token belongs to, and the token's kind."
  @spec token_owner(String.t()) :: {String.t(), :agent | :hook} | nil
  def token_owner(token) do
    case :ets.lookup(@table, {:token, token}) do
      [{_, owner}] -> owner
      [] -> nil
    end
  end

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:__seq, 0})
    {:ok, %{waiters: %{}}}
  end

  @impl true
  def handle_call({:put, rec}, _from, s) do
    :ets.insert(@table, {{:prompt, rec.id}, rec})

    s =
      if rec.status in @terminal do
        {ws, waiters} = Map.pop(s.waiters, rec.id, [])

        Enum.each(ws, fn {from, tref} ->
          Process.cancel_timer(tref)
          GenServer.reply(from, {:ok, rec})
        end)

        %{s | waiters: waiters}
      else
        s
      end

    {:reply, :ok, s}
  end

  def handle_call({:wait, id, timeout}, from, s) do
    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, s}

      %{status: st} = rec when st in @terminal ->
        {:reply, {:ok, rec}, s}

      rec when timeout == 0 ->
        {:reply, {:pending, rec}, s}

      _ ->
        tref = Process.send_after(self(), {:wait_timeout, id, from}, timeout)

        {:noreply,
         %{s | waiters: Map.update(s.waiters, id, [{from, tref}], &[{from, tref} | &1])}}
    end
  end

  @impl true
  def handle_info({:wait_timeout, id, from}, s) do
    ws = Map.get(s.waiters, id, [])

    case Enum.split_with(ws, fn {f, _} -> f == from end) do
      {[_], rest} ->
        GenServer.reply(from, {:pending, get(id)})
        {:noreply, %{s | waiters: Map.put(s.waiters, id, rest)}}

      _ ->
        {:noreply, s}
    end
  end
end
