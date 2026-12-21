defmodule GenAgentServer.FakeBackend do
  @moduledoc """
  Deterministic test backend. Conversations are kept in a public ETS table
  keyed by session id, so resuming a session id restores its history across
  agent restarts. Prompts: "slow:<ms>" sleeps, "crash" raises in the turn
  task, "tool" emits a tool_use, "fail" returns an error terminal, and "priced"
  reports cost and cache tokens. "block:<label>" signals the registered
  TurnObserver and waits for cancellation.
  """
  @behaviour GenAgent.Backend
  alias GenAgent.Event

  @known [:persona_tag, :delay_ms, :mode, :env, :token_note, :scope, :working_dir, :cwd]

  @impl true
  def options_schema do
    [
      persona_tag: %{type: :string},
      delay_ms: %{type: :integer},
      mode: %{type: :atom, values: [:normal, :loud], doc: "text casing"},
      legacy_flag: %{type: :boolean, internal: true, doc: "managed by the backend"},
      env: %{type: :map, sensitive: true},
      token_note: %{type: :string, secret: true},
      working_dir: %{type: :string, sensitive: true},
      cwd: %{type: :string, sensitive: true},
      scope: %{type: :string, sensitive: true, doc: "security posture, not a credential"}
    ]
  end

  def table do
    if :ets.whereis(:fake_conversations) == :undefined,
      do: :ets.new(:fake_conversations, [:named_table, :public, :set])

    :fake_conversations
  end

  @impl true
  def start_session(opts) do
    case Enum.find(opts, fn {k, _} -> k not in @known end) do
      {k, _} ->
        {:error, {:unknown_option, k}}

      nil ->
        if opts[:mode] in [nil, :normal, :loud],
          do: {:ok, %{opts: opts, session_id: nil}},
          else: {:error, {:invalid_option, :mode, opts[:mode]}}
    end
  end

  @impl true
  def resume_session("lost-" <> _, _opts), do: {:error, :session_not_found}

  def resume_session(sid, opts) do
    with {:ok, s} <- start_session(opts), do: {:ok, %{s | session_id: sid}}
  end

  @impl true
  # One clause per scripted prompt of the fake backend.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def prompt(session, prompt) do
    sid = session.session_id || "sess-" <> Integer.to_string(System.unique_integer([:positive]))

    history =
      case :ets.lookup(table(), sid) do
        [{_, h}] -> h
        [] -> []
      end

    :ets.insert(table(), {sid, history ++ [prompt]})

    # The server follows a task's first prompt with its id; commands ignore it.
    echo = prompt
    [prompt | _] = String.split(prompt, "\n\n[This work is task ", parts: 2)

    stream =
      Stream.resource(
        fn -> :start end,
        fn
          :start when prompt == "progress-gated" ->
            {[Event.new(:text, %{text: "private stream text"})], {:progress_step, 1}}

          {:progress_step, step} ->
            send(__MODULE__.TurnObserver, {:backend_progress_gate, step, self()})

            receive do
              :continue_progress when step == 1 ->
                {[Event.new(:tool_use, %{name: "Read", input: %{}})], {:progress_step, 2}}

              :continue_progress ->
                {[Event.new(:result, %{text: "done", session_id: sid})], :done}
            end

          # Like the CLI backends: report the session id as soon as it is known,
          # then keep going ("session-slow:<ms>") or fail ("session-fail").
          :start when binary_part(prompt, 0, min(byte_size(prompt), 8)) == "session-" ->
            early = Event.new(:session, %{session_id: sid})

            case prompt do
              "session-slow:" <> ms -> {[early], {:sleep, String.to_integer(ms)}}
              _ -> {[early], :start_after_session}
            end

          {:sleep, ms} ->
            Process.sleep(ms)
            {[Event.new(:result, %{text: "late", session_id: sid})], :done}

          state when state in [:start, :start_after_session] ->
            _ = state

            case prompt do
              "slow:" <> ms ->
                Process.sleep(String.to_integer(ms))

              "block:" <> label ->
                send(__MODULE__.TurnObserver, {:backend_turn_started, label, self()})
                Process.sleep(:infinity)

              "crash" ->
                raise "boom"

              _ ->
                :ok
            end

            tag = session.opts[:persona_tag] || "none"

            text =
              "[#{tag}] #{echo} | history=#{length(history)} | first=#{List.first(history) || "-"}"

            text =
              if prompt == "env", do: text <> " | env=#{inspect(session.opts[:env])}", else: text

            text = if session.opts[:mode] == :loud, do: String.upcase(text), else: text

            tools =
              case prompt do
                "tool" -> [Event.new(:tool_use, %{name: "Read", input: %{}})]
                "journal-burst" -> for n <- 1..80, do: Event.new(:text, %{text: "entry #{n} "})
                _ -> []
              end

            # The normalized keys documented in GenAgent.Event.
            usage =
              if prompt in ["priced", "priced-failure"],
                do: %{
                  input_tokens: 1,
                  output_tokens: 2,
                  cached_input_tokens: 3,
                  cache_write_input_tokens: 4
                },
                else: %{input_tokens: 1, output_tokens: 2}

            result = %{text: text, session_id: sid}

            terminal =
              case prompt do
                "claude-output:" <> json ->
                  Event.new(:result, %{
                    text: "The provider's display text.",
                    session_id: sid,
                    raw: %{"structured_output" => JSON.decode!(json)}
                  })

                "codex-output:" <> _ ->
                  Event.new(:result, Map.delete(result, :text))

                "reply-bytes:" <> encoded ->
                  Event.new(:result, %{result | text: Base.decode64!(encoded)})

                p when p in ["fail", "session-fail"] ->
                  Event.new(:error, %{reason: :fake_failure})

                "struct-error" ->
                  Event.new(:error, %{reason: %RuntimeError{message: "fake struct error"}})

                "cli-exit" ->
                  Event.new(:error, %{
                    reason:
                      {:cli_exit,
                       "Error: thread/resume failed: no rollout found for thread id t-1"}
                  })

                "binary-error" ->
                  Event.new(:error, %{reason: "CLI exited unexpectedly"})

                # The legacy shape of older adapters: never clears a stored id.
                "legacy-missing" ->
                  Event.new(:error, %{reason: {:session_not_found, sid}})

                # What core 0.14 adapters return for a resume target that is gone.
                "session-missing" ->
                  Event.new(:error, %{
                    reason:
                      GenAgent.Backend.Error.new(:claude, :session_not_found, %{session_id: sid},
                        message: "No conversation found with session ID: " <> sid
                      )
                  })

                "provider-error" ->
                  reason =
                    GenAgent.Backend.Error.new(
                      :claude,
                      :authentication,
                      %{headers: ["authorization: Bearer sk-TEST-SECRET"]},
                      status: 401,
                      message: String.duplicate("x", 400)
                    )

                  Event.new(:error, %{reason: reason})

                "priced-failure" ->
                  reason = GenAgent.Backend.Error.normalize(:claude, %{cost_usd: 0.125})
                  Event.new(:error, %{reason: reason})

                "priced" ->
                  Event.new(:result, Map.merge(result, %{cost_usd: 0.125}))

                _ ->
                  Event.new(:result, result)
              end

            messages =
              case prompt do
                "codex-output:" <> answer ->
                  [
                    Event.new(:text, %{text: "Inspecting the files.", message_boundary: true}),
                    Event.new(:text, %{text: answer, message_boundary: true})
                  ]

                _ ->
                  [Event.new(:text, %{text: text})]
              end

            {tools ++ messages ++ [Event.new(:usage, usage), terminal], :done}

          :done ->
            {:halt, :done}
        end,
        fn _ -> :ok end
      )

    {:ok, stream, session}
  end

  @impl true
  def update_session(session, %{session_id: sid}) when is_binary(sid),
    do: %{session | session_id: sid}

  def update_session(session, _), do: session

  @impl true
  def reset_session(session), do: {:ok, %{session | session_id: nil}}

  @impl true
  def terminate_session(_), do: :ok
end
