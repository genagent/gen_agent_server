defmodule AgentBank.TranscriptTest do
  use ExUnit.Case, async: true

  alias AgentBank.Transcript

  defp lines(name),
    do: Path.join([__DIR__, "fixtures", name]) |> File.read!() |> String.split("\n", trim: true)

  # Fold the records of one turn: from the line index where the nth prompt starts.
  defp turns(provider, name, closing \\ nil) do
    lines(name)
    |> Enum.map(&Transcript.parse(provider, &1))
    |> Enum.chunk_while(
      [],
      fn evs, acc ->
        if Enum.any?(evs, &match?({:turn_start, _}, &1)) and acc != [],
          do: {:cont, Enum.reverse(acc), [evs]},
          else: {:cont, [evs | acc]}
      end,
      fn acc -> {:cont, Enum.reverse(acc), []} end
    )
    |> Enum.map(fn chunk ->
      Transcript.add(Transcript.turn(provider, closing), List.flatten(chunk), 1)
    end)
  end

  test "Claude TUI: each turn closes on turn_duration with its own reply and usage" do
    [t1, t2] = turns(:claude, "claude_tui.jsonl")
    assert {:turn_duration, _} = t1.end
    assert Transcript.reply(t1) == "MARK-T1"
    assert Transcript.reply(t2) == "MARK-T2"
    assert Transcript.outcome(t2) == :done
    assert Transcript.usage(t1).cache_write == 21_022
  end

  test "Claude TUI: stop_hook_summary does not close a turn unless named" do
    line = ~s({"type":"system","subtype":"stop_hook_summary"})
    t = Transcript.add(Transcript.turn(:claude), Transcript.parse(:claude, line), 1)
    assert t.end == nil

    t =
      Transcript.add(
        Transcript.turn(:claude, [:stop_hook_summary]),
        Transcript.parse(:claude, line),
        1
      )

    assert {:stop_hook_summary, _} = t.end
  end

  test "Claude repeats usage per content block: counted once per message id" do
    l =
      ~s({"type":"assistant","message":{"id":"m1","stop_reason":"end_turn","content":[{"type":"text","text":"x"}],"usage":{"input_tokens":3,"output_tokens":5}}})

    t =
      Transcript.add(
        Transcript.turn(:claude),
        Transcript.parse(:claude, l) ++ Transcript.parse(:claude, l),
        1
      )

    assert Transcript.usage(t) == %{input: 3, output: 5, cache_read: 0, cache_write: 0}
  end

  test "Codex TUI: task_complete closes each turn with the final answer" do
    [t1, t2] = turns(:codex, "codex_tui.jsonl")
    assert {:task_complete, _} = t1.end
    assert Transcript.reply(t1) == "MARK-T1"
    assert Transcript.reply(t2) == "MARK-T2"
    assert Transcript.usage(t2).cache_read == 12_207
  end

  test "Codex: commentary is not the reply and a failed task_complete fails the turn" do
    evs =
      Transcript.parse(
        :codex,
        ~s({"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}})
      ) ++
        Transcript.parse(
          :codex,
          ~s({"type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"working"}]}})
        )

    t = Transcript.add(Transcript.turn(:codex), evs, 1)
    assert Transcript.reply(t) == nil
    assert Transcript.outcome(t) == nil

    fail =
      Transcript.parse(
        :codex,
        ~s({"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":null,"error":{"message":"no"}}})
      )

    assert Transcript.outcome(Transcript.add(t, fail, 2)) == :failed
  end

  test "Codex: an end record for another turn id is ignored" do
    t =
      Transcript.add(
        Transcript.turn(:codex),
        Transcript.parse(
          :codex,
          ~s({"type":"event_msg","payload":{"type":"task_started","turn_id":"real"}})
        ),
        1
      )

    other =
      Transcript.parse(
        :codex,
        ~s({"type":"event_msg","payload":{"type":"task_complete","turn_id":"title","last_agent_message":"x"}})
      )

    assert Transcript.add(t, other, 2).end == nil
  end

  test "tail reads only complete lines from an offset" do
    path = Path.join(System.tmp_dir!(), "tail-#{System.unique_integer([:positive])}.jsonl")
    File.write!(path, "old\n")
    t = Transcript.tail(path)
    File.write!(path, "new1\nnew", [:append])
    {t, ["new1"]} = Transcript.read(t)
    File.write!(path, "2\n", [:append])
    assert {_, ["new2"]} = Transcript.read(t)
  end

  test "Codex: a second task does not take over the prompt's turn" do
    ev = fn json -> Transcript.parse(:codex, json) end

    msg = fn tid, text ->
      ~s({"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer",) <>
        ~s("content":[{"type":"output_text","text":"#{text}"}],) <>
        ~s("internal_chat_message_metadata_passthrough":{"turn_id":"#{tid}"}}})
    end

    t =
      Transcript.add(
        Transcript.turn(:codex),
        ev.(~s({"type":"event_msg","payload":{"type":"task_started","turn_id":"fg"}})) ++
          ev.(~s({"type":"event_msg","payload":{"type":"task_started","turn_id":"bg"}})) ++
          ev.(msg.("bg", "background")) ++
          ev.(
            ~s({"type":"event_msg","payload":{"type":"task_complete","turn_id":"bg","last_agent_message":"background"}})
          ) ++
          ev.(msg.("fg", "foreground")) ++
          ev.(
            ~s({"type":"event_msg","payload":{"type":"task_complete","turn_id":"fg","last_agent_message":"foreground"}})
          ),
        1
      )

    assert Transcript.reply(t) == "foreground"
    assert Transcript.outcome(t) == :done
  end

  test "Claude: a prompt quoting the interrupt marker is not an interrupt" do
    quoted =
      ~s({"type":"user","message":{"content":"[Request interrupted by user] means what?"}})

    assert [{:turn_start, _}] = Transcript.parse(:claude, quoted)

    real =
      ~s({"type":"user","interruptedMessageId":"m1","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}})

    assert [{:end, :interrupted, _}] = Transcript.parse(:claude, real)
  end
end
