defmodule GenAgentServer.JobView do
  @moduledoc false
  # Opt-in compact job projection for polling. A fixed allowlist, so new job
  # fields never leak into it; progress is limited to two integer counters.

  @fields ~w(id status submitted_at started_at finished_at)
  @metadata Enum.zip(@fields, [:"$1", :"$2", :"$3", :"$4", :"$5"]) |> Map.new()
  @counters %{"events" => :"$6", "tool_calls" => :"$7"}

  @spec parse(term) :: {:ok, :full | :summary} | {:error, :invalid_view}
  def parse(v) when v in [:full, "full"], do: {:ok, :full}
  def parse(v) when v in [:summary, "summary"], do: {:ok, :summary}
  def parse(_), do: {:error, :invalid_view}

  def apply(job, :full), do: job
  def apply(job, :summary), do: summary(job)

  def select(table, opts, role) do
    agent = :"$8"
    head = Map.put(@metadata, "agent", agent)

    guards =
      for {opt, var} <- [agent: agent, status: @metadata["status"]],
          not is_nil(opts[opt]),
          do: {:==, var, {:const, opts[opt]}}

    # A labels filter (validated, string keys) matches the job's label
    # snapshot. Runners match only jobs whose labels they may see.
    filter = opts[:labels] || %{}

    {head, guards, priv} =
      if map_size(filter) == 0 do
        {head, guards, %{}}
      else
        labels = :"$9"

        label_guards =
          Enum.flat_map(filter, fn {k, v} ->
            [
              {:is_map_key, {:const, k}, labels},
              {:"=:=", {:map_get, {:const, k}, labels}, {:const, v}}
            ]
          end)

        # As GenAgentServer.labels_visible?/2: a scoped principal matches only
        # its own jobs, the plain runner only jobs of runner_access agents.
        priv =
          case {role, opts[:scope]} do
            {:admin, _} -> %{}
            {_, %{name: name}} -> %{principal: name}
            {_, nil} -> %{runner_labels: true}
          end

        {Map.put(head, "labels", labels), guards ++ label_guards, priv}
      end

    :ets.select(table, projection(:_, head, guards, role, priv))
  end

  # A binary key is literal in a match head and lets ETS look up just that row.
  def fetch(table, id) when is_binary(id) do
    case :ets.select(table, projection(id, @metadata, [], :admin, %{})) do
      [job] -> {:ok, job}
      [] -> {:error, {:unknown_job, id}}
    end
  end

  def fetch(_table, id), do: {:error, {:unknown_job, id}}

  defp projection(key, head, guards, role, priv) do
    # Authorize counters against the private metadata in the very same ETS row.
    # Match the progress map in place so even an incomplete map copies only integers.
    owner = if role == :admin, do: priv, else: Map.put(priv, :created_by, :runner)
    any = if map_size(priv) == 0, do: :_, else: priv

    counters =
      for keys <- [~w(events tool_calls), ~w(events), ~w(tool_calls)] do
        progress = Map.take(@counters, keys)
        counter_guards = Enum.map(Map.values(progress), &{:is_integer, &1})
        projected = Map.put(@metadata, "progress", progress)
        {{key, Map.put(head, "progress", progress), owner}, guards ++ counter_guards, [projected]}
      end

    counters ++ [{{key, head, any}, guards, [@metadata]}]
  end

  def summary(job) do
    base = Map.take(job, @fields)

    case job do
      %{"progress" => %{} = p} ->
        counters =
          for k <- ~w(events tool_calls), is_integer(p[k]), into: %{}, do: {k, p[k]}

        if map_size(counters) == 0, do: base, else: Map.put(base, "progress", counters)

      _ ->
        base
    end
  end
end
