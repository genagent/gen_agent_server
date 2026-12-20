defmodule AgentBank.Transcript do
  @moduledoc """
  One reader for Claude and Codex session files, used by both backends.

  `parse/2` turns one JSONL line into normalized events. `Turn` folds the
  events after a turn's start offset into a reply, usage and an end record.
  `tail/1` reads complete lines from a byte offset.

  Turn end is a closing record (`turn_duration`, `stop_hook_summary`,
  `task_complete`, `turn_aborted`), never the last assistant message
  (joshrotenberg/context#17).
  """

  @type provider :: :claude | :codex
  @type usage :: %{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer()
        }
  @type event ::
          {:turn_start, map()}
          | {:text, String.t() | nil, String.t(), map()}
          | {:tool_call, String.t() | nil}
          | {:tool_result, String.t() | nil}
          | {:usage, String.t() | nil, usage()}
          | {:end, atom(), map()}

  ## Parsing

  @doc "Parse one line of a `provider` session file."
  @spec parse(provider(), binary()) :: [event()]
  def parse(provider, line) do
    case JSON.decode(line) do
      {:ok, %{} = r} -> record(provider, r)
      _ -> []
    end
  end

  # Claude

  defp record(:claude, %{"isSidechain" => true}), do: []

  defp record(:claude, %{"type" => "system", "subtype" => sub} = r)
       when sub in ["turn_duration", "stop_hook_summary"] do
    [{:end, String.to_atom(sub), %{duration_ms: r["durationMs"]}}]
  end

  # The interrupt record names the message it cut off.
  defp record(:claude, %{"type" => "user", "interruptedMessageId" => _}),
    do: [{:end, :interrupted, %{}}]

  defp record(:claude, %{"type" => "user", "message" => %{"content" => c}} = r) do
    cond do
      r["isMeta"] || r["isCompactSummary"] || r["isSynthetic"] -> []
      is_binary(c) -> claude_user_text(c)
      is_list(c) -> Enum.flat_map(c, &claude_user_block/1)
      true -> []
    end
  end

  defp record(:claude, %{"type" => "assistant", "message" => %{} = m} = r) do
    if m["model"] == "<synthetic>" and r["isApiErrorMessage"] != true do
      []
    else
      claude_assistant(m, r)
    end
  end

  # Codex

  defp record(:codex, %{"type" => "event_msg", "payload" => %{"type" => "task_started"} = p}) do
    [{:turn_start, %{turn_id: p["turn_id"]}}]
  end

  defp record(:codex, %{"type" => "event_msg", "payload" => %{"type" => "task_complete"} = p}) do
    [
      {:end, :task_complete,
       %{
         turn_id: p["turn_id"],
         reply: p["last_agent_message"],
         error: p["error"],
         duration_ms: p["duration_ms"]
       }}
    ]
  end

  defp record(:codex, %{"type" => "event_msg", "payload" => %{"type" => "turn_aborted"} = p}) do
    [{:end, :turn_aborted, %{turn_id: p["turn_id"], reason: p["reason"]}}]
  end

  defp record(:codex, %{
         "type" => "event_msg",
         "payload" => %{"type" => "token_count", "info" => %{} = i}
       }) do
    case i["last_token_usage"] do
      %{} = u ->
        cached = u["cached_input_tokens"] || 0

        [
          {:usage, nil,
           %{
             input: max((u["input_tokens"] || 0) - cached, 0),
             output: u["output_tokens"] || 0,
             cache_read: cached,
             cache_write: u["cache_write_input_tokens"] || 0
           }}
        ]

      _ ->
        []
    end
  end

  defp record(:codex, %{
         "type" => "response_item",
         "payload" => %{"type" => "message", "role" => "assistant"} = p
       }) do
    text =
      p["content"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => "output_text", "text" => t} -> [t]
        _ -> []
      end)
      |> Enum.join("\n")

    turn_id = get_in(p, ["internal_chat_message_metadata_passthrough", "turn_id"])

    [
      {:text, p["id"], text,
       %{final?: p["phase"] == "final_answer", phase: p["phase"], turn_id: turn_id}}
    ]
  end

  defp record(:codex, %{"type" => "response_item", "payload" => %{"type" => t} = p})
       when t in ["function_call", "custom_tool_call", "local_shell_call"] do
    [{:tool_call, p["call_id"]}]
  end

  defp record(:codex, %{"type" => "response_item", "payload" => %{"type" => t} = p})
       when t in ["function_call_output", "custom_tool_call_output"] do
    [{:tool_result, p["call_id"]}]
  end

  defp record(_, _), do: []

  # Older files have no interruptedMessageId: only the exact marker counts.
  defp claude_user_text(t)
       when t in ["[Request interrupted by user]", "[Request interrupted by user for tool use]"],
       do: [{:end, :interrupted, %{}}]

  defp claude_user_text("<" <> _), do: []
  defp claude_user_text(_), do: [{:turn_start, %{}}]

  defp claude_user_block(%{"type" => "text", "text" => t}), do: claude_user_text(t)
  defp claude_user_block(%{"type" => "tool_result"} = b), do: [{:tool_result, b["tool_use_id"]}]
  defp claude_user_block(_), do: []

  defp claude_assistant(m, r) do
    mid = m["id"]
    stop = m["stop_reason"]

    blocks =
      Enum.flat_map(List.wrap(m["content"]), fn
        %{"type" => "text", "text" => t} -> [{:text, mid, t, %{final?: stop == "end_turn"}}]
        %{"type" => "tool_use", "id" => id} -> [{:tool_call, id}]
        _ -> []
      end)

    usage =
      case m["usage"] do
        %{} = u ->
          [
            {:usage, mid,
             %{
               input: u["input_tokens"] || 0,
               output: u["output_tokens"] || 0,
               cache_read: u["cache_read_input_tokens"] || 0,
               cache_write: u["cache_creation_input_tokens"] || 0
             }}
          ]

        _ ->
          []
      end

    err =
      if r["isApiErrorMessage"] == true, do: [{:end, :api_error, %{text: m["content"]}}], else: []

    blocks ++ usage ++ err
  end

  ## Tailing

  defmodule Tail do
    @moduledoc "Complete lines of a file from a byte offset."
    defstruct path: nil, offset: 0, buffer: ""
    @type t :: %__MODULE__{path: Path.t() | nil, offset: non_neg_integer(), buffer: binary()}
  end

  @doc "A tail of `path` from its current end (or `offset`)."
  @spec tail(Path.t() | nil, non_neg_integer() | :end) :: Tail.t()
  def tail(path, offset \\ :end)
  def tail(nil, _), do: %Tail{}
  def tail(path, :end), do: %Tail{path: path, offset: size(path)}
  def tail(path, offset), do: %Tail{path: path, offset: offset}

  @doc "Size of `path`, 0 when missing."
  @spec size(Path.t() | nil) :: non_neg_integer()
  def size(nil), do: 0

  def size(path) do
    case File.stat(path) do
      {:ok, %{size: s}} -> s
      _ -> 0
    end
  end

  @doc "Read new complete lines."
  @spec read(Tail.t()) :: {Tail.t(), [binary()]}
  def read(%Tail{path: nil} = t), do: {t, []}

  def read(%Tail{path: path, offset: off} = t) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        data =
          case :file.pread(io, off, 4 * 1024 * 1024) do
            {:ok, d} -> d
            _ -> ""
          end

        File.close(io)
        all = t.buffer <> data
        parts = String.split(all, "\n")
        {lines, [rest]} = Enum.split(parts, -1)
        {%{t | offset: off + byte_size(data), buffer: rest}, Enum.reject(lines, &(&1 == ""))}

      {:error, _} ->
        {t, []}
    end
  end

  ## Turn accumulation

  defmodule Turn do
    @moduledoc """
    What a turn's records say: texts, usage per message, the end record and
    when the first assistant text was seen.
    """
    defstruct provider: nil,
              texts: [],
              usage: %{},
              usage_n: 0,
              end: nil,
              first_text_at: nil,
              open_tools: MapSet.new(),
              turn_id: nil,
              closing: []

    @type t :: %__MODULE__{}
  end

  @doc """
  A new turn accumulator. `closing` lists the end kinds that close a turn
  for this provider and backend (for example Claude TUI writes
  `stop_hook_summary` before `turn_duration`, so only the latter closes it).
  """
  @spec turn(provider(), [atom()]) :: Turn.t()
  def turn(provider, closing \\ nil),
    do: %Turn{provider: provider, closing: closing || default_closing(provider)}

  @doc "End kinds that close a turn when the backend does not say."
  @spec default_closing(provider()) :: [atom()]
  def default_closing(:claude), do: [:turn_duration, :interrupted, :api_error]
  def default_closing(:codex), do: [:task_complete, :turn_aborted]

  @doc "Fold events into a turn. `now` stamps the first assistant text."
  @spec add(Turn.t(), [event()], integer()) :: Turn.t()
  def add(%Turn{} = t, events, now), do: Enum.reduce(events, t, &add_event(&2, &1, now))

  defp add_event(%Turn{end: e} = t, _ev, _now) when e != nil, do: t

  # The first task after dispatch is the prompt's turn; a later one (such as
  # a background title task) does not take it over.
  defp add_event(t, {:turn_start, d}, _), do: %{t | turn_id: t.turn_id || d[:turn_id]}

  defp add_event(%Turn{turn_id: tid} = t, {:text, _, _, %{turn_id: other}}, _)
       when is_binary(tid) and is_binary(other) and tid != other,
       do: t

  defp add_event(t, {:text, mid, text, meta}, now) do
    first = t.first_text_at || now
    %{t | texts: t.texts ++ [{mid, text, meta}], first_text_at: first}
  end

  defp add_event(t, {:tool_call, id}, _), do: %{t | open_tools: MapSet.put(t.open_tools, id)}
  defp add_event(t, {:tool_result, id}, _), do: %{t | open_tools: MapSet.delete(t.open_tools, id)}

  # Claude repeats a message's usage on every content-block line: keep one
  # per message id. Codex token_count rows have no id: each one counts.
  defp add_event(t, {:usage, nil, u}, _) do
    n = t.usage_n + 1
    %{t | usage: Map.put(t.usage, {:n, n}, u), usage_n: n}
  end

  defp add_event(t, {:usage, mid, u}, _), do: %{t | usage: Map.put(t.usage, mid, u)}

  # A Codex end record for another turn (the hidden title turn) is ignored.
  defp add_event(%Turn{turn_id: tid} = t, {:end, _kind, %{turn_id: other}}, _)
       when is_binary(tid) and is_binary(other) and tid != other,
       do: t

  defp add_event(t, {:end, kind, data}, _) do
    if kind in t.closing, do: %{t | end: {kind, data}}, else: t
  end

  @doc "Summed usage."
  @spec usage(Turn.t()) :: AgentBank.Transcript.usage()
  def usage(%Turn{usage: u}) do
    Enum.reduce(Map.values(u), %{input: 0, output: 0, cache_read: 0, cache_write: 0}, fn x, acc ->
      Map.merge(acc, x, fn _k, a, b -> a + b end)
    end)
  end

  @doc """
  The reply: Claude's `end_turn` message text; Codex's final answer, else
  `task_complete.last_agent_message`. `nil` when the turn has none.
  """
  @spec reply(Turn.t()) :: String.t() | nil
  def reply(%Turn{provider: :claude, texts: texts}) do
    case texts |> Enum.filter(fn {_, _, m} -> m.final? end) |> List.last() do
      nil ->
        nil

      {mid, _, _} ->
        texts |> Enum.filter(fn {m, _, _} -> m == mid end) |> Enum.map_join("\n", &elem(&1, 1))
    end
  end

  def reply(%Turn{provider: :codex, texts: texts, end: e}) do
    case texts |> Enum.filter(fn {_, _, m} -> m.final? end) |> List.last() do
      {_, text, _} -> text
      nil -> task_complete_reply(e)
    end
  end

  defp task_complete_reply({:task_complete, %{reply: r}}) when is_binary(r), do: r
  defp task_complete_reply(_), do: nil

  @doc """
  The outcome the end record gives: `:done`, `:failed` or `:interrupted`,
  or `nil` while the turn is open.
  """
  @spec outcome(Turn.t()) :: :done | :failed | :interrupted | nil
  def outcome(%Turn{end: nil}), do: nil
  def outcome(%Turn{end: {:task_complete, %{error: err}}}) when err != nil, do: :failed
  def outcome(%Turn{end: {:api_error, _}}), do: :failed
  def outcome(%Turn{end: {k, _}}) when k in [:interrupted, :turn_aborted], do: :interrupted
  def outcome(%Turn{} = t), do: if(reply(t), do: :done, else: :failed)
end
