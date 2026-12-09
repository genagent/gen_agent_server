defmodule GenAgentServer.JobView do
  @moduledoc false
  # Opt-in compact job projection for polling. A fixed allowlist, so new job
  # fields never leak into it; progress is limited to two integer counters.

  @fields ~w(id status submitted_at started_at finished_at)

  @spec parse(term) :: {:ok, :full | :summary} | {:error, :invalid_view}
  def parse(v) when v in [:full, "full"], do: {:ok, :full}
  def parse(v) when v in [:summary, "summary"], do: {:ok, :summary}
  def parse(_), do: {:error, :invalid_view}

  def apply(job, :full), do: job
  def apply(job, :summary), do: summary(job)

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
