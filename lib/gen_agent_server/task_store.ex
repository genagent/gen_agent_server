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
  use Agent
  @behaviour GenAgentServer.TaskStore

  @closed ~w(done dropped)

  def start_link(opts), do: Agent.start_link(fn -> %{tasks: %{}, events: [], last: 0} end, opts)

  @impl true
  def init(_opts), do: start_link([])

  @impl true
  def commit(ref, record, events) do
    Agent.update(ref, fn s ->
      s = put_in(s.tasks[record["id"]], record)

      Enum.reduce(events, s, fn event, s ->
        id = s.last + 1
        %{s | last: id, events: [Map.put(event, "id", id) | s.events]}
      end)
    end)
  end

  @impl true
  def delete(ref, id), do: Agent.update(ref, &%{&1 | tasks: Map.delete(&1.tasks, id)})

  @impl true
  def get(ref, id), do: {:ok, Agent.get(ref, & &1.tasks[id])}

  @impl true
  def list(ref, filters), do: {:ok, Agent.get(ref, &select(&1, filters))}

  @impl true
  def events(ref, task_id, limit) do
    events = Agent.get(ref, & &1.events)

    {:ok,
     events |> Enum.filter(&(&1["task_id"] == task_id)) |> Enum.take(limit) |> Enum.reverse()}
  end

  @impl true
  def changes(ref, after_id, filters, limit) do
    Agent.get(ref, fn s ->
      events =
        s.events
        |> Enum.reverse()
        |> Stream.filter(&(&1["id"] > after_id and matches?(s.tasks[&1["task_id"]], filters)))
        |> Enum.take(limit)

      {:ok, {events, s.last}}
    end)
  end

  @impl true
  def snapshot(ref, filters, limit) do
    Agent.get(ref, fn s ->
      records = select(s, Map.put(filters, :open, true))
      {:ok, {Enum.take(records, limit), length(records), s.last}}
    end)
  end

  @impl true
  def close(ref), do: Agent.stop(ref)

  defp select(s, filters) do
    records =
      s.tasks
      |> Map.values()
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
