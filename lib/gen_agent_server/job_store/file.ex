defmodule GenAgentServer.JobStore.File do
  @moduledoc "Single-writer JSON lines log, compacted atomically on recovery and during sweeps."
  @behaviour GenAgentServer.JobStore

  @impl true
  def init(opts) do
    path = Path.expand(Keyword.fetch!(opts, :path))
    dir = Path.dirname(path)
    prefix = Path.basename(path) <> "."

    with :ok <- File.mkdir_p(dir),
         {:ok, names} <- File.ls(dir) do
      # Match only our basename and the 12-byte URL-safe nonce from rewrite.
      for name <- names,
          String.starts_with?(name, prefix),
          String.match?(String.replace_prefix(name, prefix, ""), ~r/\A[A-Za-z0-9_-]{16}\.tmp\z/) do
        File.rm!(Path.join(dir, name))
      end

      {:ok, path}
    end
  end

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
  def put(path, record), do: append(path, %{"put" => record}, false)
  @impl true
  def put_durable(path, record), do: append(path, %{"put" => record}, true)
  @impl true
  def delete(path, ids), do: append(path, %{"delete" => ids}, false)

  # A short write (e.g. disk full) must not become a corrupt interior line
  # when the next append succeeds. Roll back to the previous boundary.
  defp append(path, entry, sync?) do
    line = [JSON.encode!(entry), "\n"]

    with {:ok, io} <- :file.open(path, [:raw, :binary, :read, :write, :append]) do
      result =
        with :ok <- File.chmod(path, 0o600),
             {:ok, offset} <- :file.position(io, :eof) do
          case :file.write(io, line) do
            :ok when sync? ->
              # A failed sync reports failure; roll the line back with it.
              with {:error, _} = error <- :file.datasync(io) do
                # Rollback on each failure path of one append.
                # credo:disable-for-next-line Credo.Check.Refactor.Nesting
                with {:ok, _} <- :file.position(io, offset), do: :file.truncate(io)
                error
              end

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
             :ok <- sync(tmp, []),
             :ok <- sync(Path.dirname(path), [:directory]),
             :ok <- File.rename(tmp, path),
             do: sync(Path.dirname(path), [:directory])
      after
        File.rm(tmp)
      end
    end
  end

  # Some filesystems cannot open or sync directory descriptors.
  defp sync(path, opts) do
    result =
      with {:ok, io} <- :file.open(path, [:read, :raw | opts]) do
        try do
          :file.sync(io)
        after
          :file.close(io)
        end
      end

    case result do
      {:error, reason}
      when opts == [:directory] and reason in [:eisdir, :enotsup, :einval, :enotsys, :eacces] ->
        :ok

      other ->
        other
    end
  end
end
