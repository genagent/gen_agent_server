defmodule GenAgentServer.JobChanges do
  @moduledoc false

  @retention 256

  defstruct [:epoch, position: 0, entries: :queue.new()]

  def new do
    %__MODULE__{epoch: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)}
  end

  def record(log, id, status, labels) do
    entries = :queue.in(%{"id" => id, "status" => status, "labels" => labels}, log.entries)
    entries = if log.position >= @retention, do: :queue.drop(entries), else: entries
    %{log | position: log.position + 1, entries: entries}
  end

  def cursor(log), do: encode(log.epoch, log.position)

  # The oldest retained transitions of this epoch, as a page with a cursor
  # after them. `complete` says whether nothing has been dropped yet, so the
  # page starts at the first transition of the run.
  def oldest(log, limit) do
    first = first_retained(log)
    log |> changes(first, 0, limit) |> Map.put("complete", first == 0)
  end

  # Every retained transition, oldest first, with whether it reaches the start
  # of the run. The cursor after them is `cursor/1`.
  def retained(log), do: {:queue.to_list(log.entries), first_retained(log) == 0}

  # The position of the oldest transition still kept.
  defp first_retained(log), do: max(log.position - @retention, 0)

  def page(log, cursor, limit) do
    oldest = first_retained(log)

    with {:ok, epoch, position} <- decode(cursor) do
      cond do
        epoch != log.epoch -> :stale
        position > log.position -> {:error, :invalid_cursor}
        position < oldest -> :stale
        true -> changes(log, position, position - oldest, limit)
      end
    end
  end

  defp changes(log, position, offset, limit) do
    entries = log.entries |> :queue.to_list() |> Enum.slice(offset, limit)
    next = position + length(entries)

    %{
      "changes" => entries,
      "cursor" => encode(log.epoch, next),
      "has_more" => next < log.position
    }
  end

  defp encode(epoch, position), do: epoch <> ":" <> Integer.to_string(position)

  defp decode(<<epoch::binary-size(32), ":", offset::binary>>)
       when byte_size(offset) in 1..20 do
    with {:ok, _} <- Base.decode16(epoch, case: :lower),
         {position, ""} when position >= 0 <- Integer.parse(offset),
         true <- offset == Integer.to_string(position) do
      {:ok, epoch, position}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp decode(_), do: {:error, :invalid_cursor}
end
