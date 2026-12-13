defmodule GenAgentServer.Usage do
  @moduledoc false
  use GenServer

  # Normalized keys documented in GenAgent.Event; every adapter reports them.
  @metrics ~w(input_tokens output_tokens cached_input_tokens cache_write_input_tokens)
  @empty Map.merge(Map.new(@metrics, &{&1, 0}), %{
           "jobs" => %{},
           "turns" => 0,
           "cost_usd" => nil
         })

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))

  # `task` is the incarnation of a task agent, nil for any other agent.
  def record(server, job, task), do: GenServer.call(server, {:record, job, task})

  def snapshot(server, opts), do: GenServer.call(server, {:snapshot, opts})

  @impl true
  def init(:ok), do: {:ok, :ets.new(__MODULE__, [:set, :private])}

  @impl true
  def handle_call({:record, job, task}, _from, table) do
    agent = unless job["ephemeral"], do: job["agent"]
    key = {agent, job["persona"], job["backend"], task}
    usage = job["usage"] || %{}

    counts =
      Map.new(@metrics, fn field -> {field, numeric(usage[field]) || 0} end)
      |> Map.merge(%{
        "jobs" => %{job["status"] => 1},
        "turns" => if(job["started_at"] || job["status"] == "completed", do: 1, else: 0),
        "cost_usd" => job["cost_usd"]
      })

    previous =
      case :ets.lookup(table, key) do
        [{^key, totals}] -> totals
        [] -> @empty
      end

    :ets.insert(table, {key, add(previous, counts)})
    {:reply, :ok, table}
  end

  def handle_call({:snapshot, opts}, _from, table) do
    pattern = {opts[:agent] || :_, opts[:persona] || :_, opts[:backend] || :_, :_}

    rows = :ets.match_object(table, {pattern, :_})

    # The caller looks up what a runner reaches, only if it matters.
    if opts[:actor] == :runner and is_nil(opts[:reachable]) and Enum.any?(rows, &task_row?/1),
      do: {:reply, :task_usage, table},
      else: {:reply, totals(rows, opts[:reachable]), table}
  end

  defp totals(rows, reachable) do
    rows
    |> Enum.filter(&shown?(&1, reachable))
    |> Enum.reduce(
      %{"agents" => %{}, "personas" => %{}, "backends" => %{}, "total" => @empty},
      fn {{agent, persona, backend, _task}, counts}, acc ->
        acc
        |> update_group("agents", agent, counts)
        |> update_group("personas", persona, counts)
        |> update_group("backends", backend, counts)
        |> Map.update!("total", &add(&1, counts))
      end
    )
  end

  defp task_row?({{_, _, _, task}, _}), do: task != nil

  # `reachable` is given for runners only, when there are task rows.
  defp shown?(_row, nil), do: true
  defp shown?({{_, _, _, nil}, _}, _reachable), do: true
  defp shown?({{agent, _, _, task}, _}, reachable), do: reachable[agent] == task

  defp update_group(acc, _group, nil, _counts), do: acc

  defp update_group(acc, group, name, counts),
    do: update_in(acc[group], &Map.update(&1, name, counts, fn totals -> add(totals, counts) end))

  defp add(left, right) do
    Map.merge(left, right, fn
      "jobs", a, b -> Map.merge(a, b, fn _status, x, y -> x + y end)
      "cost_usd", nil, b -> b
      "cost_usd", a, nil -> a
      _metric, a, b -> a + b
    end)
  end

  defp numeric(value) when is_number(value), do: value
  defp numeric(_value), do: nil
end
