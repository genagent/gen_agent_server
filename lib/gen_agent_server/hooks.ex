defmodule GenAgentServer.Hooks do
  @moduledoc false
  # Experimental provider hooks (Claude only). Two parts:
  #
  #   * Launch wiring: for an agent with the server option `hooks: true`, the
  #     manager adds Claude `settings` with command hooks running
  #     `bin/gas hook --agent NAME --url URL --token-file PATH`. Only paths and
  #     names: never a token value.
  #   * A process holding, per hooks-enabled agent, a bounded in-memory inbox
  #     and content-free counters. The manager enables and disables agents
  #     here; hook calls and messages never wait on the manager.
  #
  # Hooks fail open (see `bin/gas hook`) and are not a security boundary.
  use GenServer

  @max_messages 20
  @max_bytes 4096
  @max_from 64
  @hook_timeout_s 5
  @events ~w(SessionStart UserPromptSubmit PostToolUse Stop SubagentStart SubagentStop)
  @context_events ~w(PostToolUse UserPromptSubmit)
  @gas Path.expand("../../bin/gas", __DIR__)

  def max_messages, do: @max_messages
  def max_bytes, do: @max_bytes
  def events, do: @events

  # ------------------------------------------------------------ launch wiring

  @doc "The base hook command: the absolute path of `bin/gas`, shell-quoted, plus `hook`."
  def default_command, do: shell_quote(@gas) <> " hook"

  @doc """
  The hook command for agent `name`: the base command with the agent, server
  URL and runner token file as shell-quoted flags. The wiring is in the
  command, not the environment: Claude Code applies the `env` of the user's
  settings to hook commands, overriding the process environment.
  """
  def command(base, name, url, token_file) do
    Enum.join(
      [
        base,
        "--agent",
        shell_quote(name),
        "--url",
        shell_quote(url),
        "--token-file",
        shell_quote(token_file)
      ],
      " "
    )
  end

  @doc "Claude settings JSON with one command hook per supported event."
  def settings_json(command) do
    hook = %{"type" => "command", "command" => command, "timeout" => @hook_timeout_s}

    hooks =
      Map.new(@events, fn
        "PostToolUse" = e -> {e, [%{"matcher" => "*", "hooks" => [hook]}]}
        e -> {e, [%{"hooks" => [hook]}]}
      end)

    JSON.encode!(%{"hooks" => hooks})
  end

  @doc """
  Checks that an agent with `hooks: true` can be wired: a backend that
  supports hooks, no `settings` of its own, not `bare` (Claude skips hooks in
  bare mode), and a server that serves HTTP with a runner token file. With an
  agent `name`, returns the options with the hook `settings` added. Without
  one (persona validation) only checks.
  """
  def wire(backend_spec, backend, options, config, name) do
    cond do
      Map.get(backend_spec, :hooks) != :claude ->
        {:error, {:hooks_unsupported_backend, backend}}

      Map.has_key?(options, "settings") ->
        {:error, :hooks_with_settings}

      options["bare"] == true ->
        {:error, :hooks_with_bare}

      not is_binary(config[:url]) ->
        {:error, {:hooks_unavailable, :no_http}}

      not is_binary(config[:token_file]) ->
        {:error, {:hooks_unavailable, :no_runner_token}}

      is_nil(name) ->
        {:ok, options}

      true ->
        base = config[:command] || default_command()
        command = command(base, name, config[:url], config[:token_file])
        {:ok, Map.put(options, "settings", settings_json(command))}
    end
  end

  defp shell_quote(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"

  # ------------------------------------------------------------------ client

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))

  @doc "Mark `name` hooks-enabled (keeps an existing inbox and counters)."
  def enable(server, name, runner_access?),
    do: GenServer.call(server, {:enable, name, runner_access? == true})

  @doc """
  Mark `name` not running (its process exited; a restart enables it again).
  Messages are refused meanwhile; queued ones are kept.
  """
  def stopped(server, name), do: GenServer.call(server, {:stopped, name})

  @doc "Forget `name`: its inbox and counters are dropped."
  def disable(server, name), do: GenServer.call(server, {:disable, name})

  @doc "Counters of a hooks-enabled agent, else nil."
  def counters(server, name), do: GenServer.call(server, {:counters, name})

  @doc """
  Queue `text` for `name`. `from` is a self-asserted label (default
  `"unknown"`). Returns `{:ok, pending}` or `{:error, reason}`, where
  `:not_enabled` covers both unknown agents and agents without hooks (and,
  for a runner, agents it may not reach).
  """
  def message(server, name, text, from, role) do
    with :ok <- valid_text(text),
         {:ok, from} <- valid_from(from),
         do: GenServer.call(server, {:message, name, text, from, role})
  end

  @doc "Record a hook event; returns `{:ok, output | nil}` or `{:error, :not_enabled}`."
  def event(server, name, event, role) when is_map(event),
    do: GenServer.call(server, {:event, name, event, role})

  def event(_server, _name, _event, _role), do: {:error, :invalid_event}

  defp valid_text(text) when is_binary(text) and byte_size(text) > @max_bytes,
    do: {:error, {:message_too_large, @max_bytes}}

  defp valid_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "",
      do: :ok,
      else: {:error, {:invalid_message, :text}}
  end

  defp valid_text(_text), do: {:error, {:invalid_message, :text}}

  # One line per message, framed with the sender in quotes: `from` is short,
  # printable and has no quote.
  defp valid_from(nil), do: {:ok, "unknown"}

  defp valid_from(from) when is_binary(from) do
    if byte_size(from) in 1..@max_from and String.valid?(from) and
         not String.contains?(from, "\"") and not Regex.match?(~r/[\p{C}]/u, from),
       do: {:ok, from},
       else: {:error, {:invalid_message, :from}}
  end

  defp valid_from(_from), do: {:error, {:invalid_message, :from}}

  @doc "The additionalContext for a list of `{from, text}` messages, oldest first."
  def format(messages) do
    Enum.map_join(messages, "\n", fn {from, text} ->
      # Keep one line per message, so text cannot pose as another message.
      text = text |> String.replace(["\r\n", "\r", "\n"], "\\n")
      ~s[Message from agent "#{from}" via gen_agent_server (not from the user): #{text}]
    end)
  end

  # ------------------------------------------------------------------ server

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:enable, n, runner?}, _f, s) do
    entry = Map.get(s, n, %{inbox: :queue.new(), counters: new_counters()})
    entry = Map.merge(entry, %{runner_access: runner?, running: true})
    {:reply, :ok, Map.put(s, n, entry)}
  end

  def handle_call({:stopped, n}, _f, s) do
    s = if Map.has_key?(s, n), do: put_in(s[n].running, false), else: s
    {:reply, :ok, s}
  end

  def handle_call({:disable, n}, _f, s), do: {:reply, :ok, Map.delete(s, n)}

  def handle_call({:counters, n}, _f, s) do
    case Map.fetch(s, n) do
      {:ok, entry} -> {:reply, Map.put(entry.counters, "pending", :queue.len(entry.inbox)), s}
      :error -> {:reply, nil, s}
    end
  end

  def handle_call({:message, n, text, from, role}, _f, s) do
    with {:ok, entry} <- reachable(s, n, role) do
      cond do
        not entry.running ->
          {:reply, {:error, {:message_agent_not_running, n}}, s}

        :queue.len(entry.inbox) >= @max_messages ->
          {:reply, {:error, {:inbox_full, @max_messages}}, s}

        true ->
          inbox = :queue.in({from, text}, entry.inbox)
          {:reply, {:ok, :queue.len(inbox)}, Map.put(s, n, %{entry | inbox: inbox})}
      end
    else
      e -> {:reply, e, s}
    end
  end

  def handle_call({:event, n, event, role}, _f, s) do
    with {:ok, entry} <- reachable(s, n, role) do
      name = event["hook_event_name"]
      counters = count(entry.counters, name, event["tool_name"])

      {output, entry} =
        if name in @context_events and not :queue.is_empty(entry.inbox) do
          messages = :queue.to_list(entry.inbox)

          output = %{
            "hookSpecificOutput" => %{
              "hookEventName" => name,
              "additionalContext" => format(messages)
            }
          }

          counters = Map.update!(counters, "delivered", &(&1 + length(messages)))
          {output, %{entry | inbox: :queue.new(), counters: counters}}
        else
          {nil, %{entry | counters: counters}}
        end

      {:reply, {:ok, output}, Map.put(s, n, entry)}
    else
      e -> {:reply, e, s}
    end
  end

  # A runner cannot tell an agent it may not reach from one without hooks.
  defp reachable(s, n, role) do
    case Map.fetch(s, n) do
      {:ok, %{runner_access: false}} when role == :runner -> {:error, :not_enabled}
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, :not_enabled}
    end
  end

  defp new_counters,
    do: %{
      "events" => 0,
      "delivered" => 0,
      "last_event" => nil,
      "last_tool" => nil,
      "last_event_at" => nil
    }

  # Content-free: an event name from the known set, a tool name of a bounded
  # identifier shape, a count and a time. Never tool input, output or prompts.
  defp count(counters, name, tool) do
    counters
    |> Map.update!("events", &(&1 + 1))
    |> Map.put("last_event", if(name in @events, do: name, else: "other"))
    |> Map.put("last_event_at", DateTime.utc_now() |> DateTime.to_iso8601())
    |> then(fn c -> if t = tool_label(tool), do: Map.put(c, "last_tool", t), else: c end)
  end

  defp tool_label(tool) when is_binary(tool) and byte_size(tool) <= 128 do
    if Regex.match?(~r/^[A-Za-z0-9_.:-]+$/, tool), do: tool, else: "other"
  end

  defp tool_label(nil), do: nil
  defp tool_label(_tool), do: "other"
end
