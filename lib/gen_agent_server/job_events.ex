defmodule GenAgentServer.JobEvents do
  @moduledoc false

  @retention 64
  @empty {:queue.new(), 0}
  @kinds ~w(session text thinking tool_use tool_result usage result error)a

  def epoch, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  def record(log, kind, timestamp) do
    {entries, position} = log || @empty
    kind = if kind in @kinds, do: Atom.to_string(kind), else: "activity"
    entry = %{"kind" => kind, "received_at" => timestamp}
    entries = :queue.in(entry, entries)
    entries = if position >= @retention, do: :queue.drop(entries), else: entries
    {entries, position + 1}
  end

  def page(log, {epoch, restored?}, cursor, limit) do
    {entries, last} = log || @empty
    first = max(last - @retention, 0)

    with {:ok, offset, gap?} <- start(cursor, epoch, first, last, restored?) do
      events = entries |> :queue.to_list() |> Enum.slice(offset - first, limit)
      next = offset + length(events)

      {:ok,
       %{
         "events" => events,
         "cursor" => epoch <> ":" <> Integer.to_string(next),
         "has_more" => next < last,
         "gap" => gap?
       }}
    end
  end

  defp start(nil, _epoch, first, _last, restored?), do: {:ok, first, restored? or first > 0}

  defp start(cursor, epoch, first, last, _restored?) do
    case decode(cursor) do
      {:ok, ^epoch, offset} when offset > last -> {:error, :invalid_cursor}
      {:ok, ^epoch, offset} -> {:ok, max(first, offset), offset < first}
      {:ok, _other_epoch, _offset} -> {:ok, first, true}
      :error -> {:error, :invalid_cursor}
    end
  end

  defp decode(<<epoch::binary-size(32), ":", offset::binary>>)
       when byte_size(offset) in 1..20 do
    with {:ok, _} <- Base.decode16(epoch, case: :lower),
         {position, ""} when position >= 0 <- Integer.parse(offset),
         true <- offset == Integer.to_string(position) do
      {:ok, epoch, position}
    else
      _ -> :error
    end
  end

  defp decode(_), do: :error
end
