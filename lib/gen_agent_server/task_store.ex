defmodule GenAgentServer.TaskStore do
  @moduledoc """
  Storage for task records and their events. Tasks exist only when `:task_store`
  is configured, with `{GenAgentServer.TaskStore.SQLite, path: path}` for a
  single server or `{GenAgentServer.TaskStore.Memory, []}` in tests.

  Records are string-keyed, JSON-safe maps. Events are
  `%{"task_id", "kind", "payload", "at"}`; the store assigns each one an
  increasing integer `"id"`. Only one process (the server's task process) calls
  a store, so reads made within one callback are consistent.

  List filters are atom keys, all optional: `:state`, `:open` (not done or
  dropped), `:owner`, `:tag`, `:job_id`, `:idempotency_key`, `:updated_since`
  (inclusive) and `:limit`. Change and snapshot filters use `:owner` and `:tag`.
  """

  @type filters :: map()

  @callback init(keyword()) :: {:ok, term()} | {:error, term()}
  @doc "Upsert the record and append the events, all or nothing."
  @callback commit(term(), map(), [map()]) :: :ok | {:error, term()}
  @doc "Remove a record that has no events: a start that was refused."
  @callback delete(term(), String.t()) :: :ok | {:error, term()}
  @callback get(term(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  @doc "Matching records, newest `updated_at` first."
  @callback list(term(), filters()) :: {:ok, [map()]} | {:error, term()}
  @doc "The last `limit` events of a task, oldest first."
  @callback events(term(), String.t(), pos_integer()) :: {:ok, [map()]} | {:error, term()}
  @doc "Up to `limit` events after `after_id` in id order, and the newest event id."
  @callback changes(term(), non_neg_integer(), filters(), pos_integer()) ::
              {:ok, {[map()], non_neg_integer()}} | {:error, term()}
  @doc "Up to `limit` open records, their total number and the newest event id."
  @callback snapshot(term(), filters(), pos_integer()) ::
              {:ok, {[map()], non_neg_integer(), non_neg_integer()}} | {:error, term()}
  @callback close(term()) :: :ok
end

defmodule GenAgentServer.TaskStore.Memory do
  @moduledoc "No durable storage. Tasks and events live until the server stops."
  @behaviour GenAgentServer.TaskStore

  @closed ~w(done dropped)

  @impl true
  def init(_opts) do
    ref = :ets.new(:task_records, [:ordered_set, :public])
    :ets.insert(ref, {:last_event, 0})
    {:ok, ref}
  end

  @impl true
  def commit(ref, record, events) do
    last = last_event(ref)
    indexed = Enum.with_index(events, last + 1)
    entries = Enum.map(indexed, fn {event, id} -> {{:event, id}, Map.put(event, "id", id)} end)

    # The task record, appended events and cursor are visible together.
    :ets.insert(ref, [
      {{:task, record["id"]}, record},
      {:last_event, last + length(events)} | entries
    ])

    :ok
  end

  @impl true
  def delete(ref, id) do
    :ets.delete(ref, {:task, id})
    :ok
  end

  @impl true
  def get(ref, id), do: {:ok, task(ref, id)}

  @impl true
  def list(ref, filters), do: {:ok, select(ref, filters)}

  @impl true
  def events(ref, task_id, limit) do
    events =
      ref
      |> :ets.select_reverse([{{{:event, :_}, :"$1"}, [], [:"$1"]}])
      |> Stream.filter(&(&1["task_id"] == task_id))
      |> Enum.take(limit)
      |> Enum.reverse()

    {:ok, events}
  end

  @impl true
  def changes(ref, after_id, filters, limit) do
    events = :ets.select(ref, [{{{:event, :"$1"}, :"$2"}, [{:>, :"$1", after_id}], [:"$2"]}])

    events =
      events
      |> Stream.filter(&matches?(task(ref, &1["task_id"]), filters))
      |> Enum.take(limit)

    {:ok, {events, last_event(ref)}}
  end

  @impl true
  def snapshot(ref, filters, limit) do
    records = select(ref, Map.put(filters, :open, true))
    {:ok, {Enum.take(records, limit), length(records), last_event(ref)}}
  end

  @impl true
  def close(ref) do
    :ets.delete(ref)
    :ok
  end

  defp task(ref, id), do: :ets.lookup_element(ref, {:task, id}, 2, nil)
  defp last_event(ref), do: :ets.lookup_element(ref, :last_event, 2)

  defp select(ref, filters) do
    guards =
      for {key, value} <- filters,
          key in [:state, :owner, :job_id, :idempotency_key],
          is_binary(value) do
        {:"=:=", {:map_get, Atom.to_string(key), :"$1"}, value}
      end

    records =
      ref
      |> :ets.select([{{{:task, :_}, :"$1"}, guards, [:"$1"]}])
      |> Enum.filter(&matches?(&1, filters))
      |> Enum.sort_by(&{&1["updated_at"], &1["id"]}, :desc)

    case filters[:limit] do
      nil -> records
      limit -> Enum.take(records, limit)
    end
  end

  defp matches?(record, filters) do
    Enum.all?(filters, fn
      {:limit, _} -> true
      {:open, true} -> record["state"] not in @closed
      {:tag, tag} -> tag in record["tags"]
      {:updated_since, at} -> record["updated_at"] >= at
      {key, value} -> record[Atom.to_string(key)] == value
    end)
  end
end
