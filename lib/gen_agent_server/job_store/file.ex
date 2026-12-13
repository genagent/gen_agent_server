defmodule GenAgentServer.JobStore.File do
  @moduledoc "Single-writer JSON lines log, compacted atomically on recovery and during sweeps."
  @behaviour GenAgentServer.JobStore

  @impl true
  def init(opts), do: {:ok, Path.expand(Keyword.fetch!(opts, :path))}

  @impl true
  def load(path) do
    with {:ok, records} <- read(path),
         :ok <- rewrite(path, records) do
      {:ok, records}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, data} -> replay(:binary.split(data, "\n", [:global]), 1, %{})
      {:error, :enoent} -> {:ok, []}
      {:error, reason} -> {:error, {:job_store_read_failed, path, reason}}
    end
  end

  # Only the unterminated tail can be a partial write.
  defp replay([""], _, records), do: {:ok, Map.values(records)}
  defp replay([], _, records), do: {:ok, Map.values(records)}

  defp replay([line | rest], number, records) do
    case JSON.decode(line) do
      {:ok, %{"put" => record} = entry} when map_size(entry) == 1 ->
        if valid?(record),
          do: replay(rest, number + 1, Map.put(records, record["job"]["id"], record)),
          else: {:error, {:corrupt_job_log, number}}

      {:ok, %{"delete" => ids} = entry} when map_size(entry) == 1 and is_list(ids) ->
        if Enum.all?(ids, &is_binary/1),
          do: replay(rest, number + 1, Map.drop(records, ids)),
          else: {:error, {:corrupt_job_log, number}}

      {:error, _} when rest == [] ->
        {:ok, Map.values(records)}

      _ ->
        {:error, {:corrupt_job_log, number}}
    end
  end

  defp valid?(%{
         "created_by" => role,
         "job" => %{
           "id" => id,
           "agent" => agent,
           "status" => status,
           "progress" => %{"events" => events, "tool_calls" => calls},
           "submitted_at" => submitted,
           "finished_at" => finished
         }
       })
       when role in ["admin", "runner"] and is_binary(id) and is_binary(agent) and
              is_integer(events) and is_integer(calls) do
    timestamp?(submitted) and
      (status in ~w(queued running) or
         (status in ~w(completed failed interrupted cancelled lost) and timestamp?(finished)))
  end

  defp valid?(_), do: false

  defp timestamp?(value),
    do: is_binary(value) and match?({:ok, _, _}, DateTime.from_iso8601(value))

  @impl true
  def put(path, record), do: append(path, %{"put" => record})
  @impl true
  def delete(path, ids), do: append(path, %{"delete" => ids})

  # A short write (e.g. disk full) must not become a corrupt interior line
  # when the next append succeeds. Roll back to the previous boundary.
  defp append(path, entry) do
    line = [JSON.encode!(entry), "\n"]

    with {:ok, io} <- :file.open(path, [:raw, :binary, :read, :write, :append]) do
      result =
        with :ok <- File.chmod(path, 0o600),
             {:ok, offset} <- :file.position(io, :eof) do
          case :file.write(io, line) do
            :ok ->
              :ok

            error ->
              with {:ok, _} <- :file.position(io, offset), do: :file.truncate(io)
              error
          end
        end

      close = :file.close(io)
      if result == :ok, do: close, else: result
    end
  end

  defp rewrite(path, records) do
    tmp =
      path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- File.write(tmp, Enum.map(records, &[JSON.encode!(%{"put" => &1}), "\n"])),
             do: File.rename(tmp, path)
      after
        File.rm(tmp)
      end
    end
  end
end
