defmodule GenAgentServer.Hooks do
  @moduledoc false
  # Experimental provider hooks (Claude only). Two parts:
  #
  #   * Launch wiring: for an agent with the server option `hooks: true`, the
  #     manager adds Claude `settings` with command hooks running
  #     `bin/gas hook --agent NAME --generation G --url URL --token-file PATH`.
  #     Only paths, names and a launch generation: never a token value.
  #   * A process holding, per hooks-enabled agent, a bounded in-memory inbox
  #     and content-free counters. The manager resets it when it starts and
  #     registers every launch here with a fresh generation and the agent's
  #     pid. This process monitors both the agent and the registering manager:
  #     when either goes down the entry stops being deliverable at once,
  #     before a new manager's reset arrives. Hook calls and messages never
  #     wait on the manager.
  #
  # Delivery is at most once: a context event takes the queued messages and
  # hands them to the hook in its reply. If the hook fails after that, they
  # are lost. Hooks fail open (see `bin/gas hook`) and are not a security
  # boundary.
  use GenServer

  @max_messages 20
  @max_bytes 4096
  @max_from 64
  @hook_timeout_s 5
  @events ~w(SessionStart UserPromptSubmit PostToolUse Stop SubagentStart SubagentStop)
  @context_events ~w(PostToolUse UserPromptSubmit)
  @gas Path.expand("../../bin/gas", __DIR__)

  # Every Unicode line break (CRLF first), so message text stays on its line.
  @line_breaks ~r/\r\n|[\n\v\f\r\x{85}\x{2028}\x{2029}]/u
  # Other controls and format characters (bidi overrides, zero width, ...)
  # that could obscure attribution. Tab is kept.
  @controls ~r/[^\P{Cc}\t]|\p{Cf}/u

  def max_messages, do: @max_messages
  def max_bytes, do: @max_bytes
  def events, do: @events

  # ------------------------------------------------------------ launch wiring

  @doc "The base hook command: the absolute path of `bin/gas`, shell-quoted, plus `hook`."
  def default_command, do: shell_quote(@gas) <> " hook"

  @doc """
  The hook command for one launch of agent `name`: the base command with the
  agent, launch generation, server URL and runner token file as shell-quoted
  flags. The wiring is in the command, not the environment: Claude Code
  applies the `env` of the user's settings to hook commands, overriding the
  process environment.
  """
  def command(base, name, generation, url, token_file) do
    Enum.join(
      [
        base,
        "--agent",
        shell_quote(name),
        "--generation",
        shell_quote(generation),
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
  supports hooks, no `settings` of its own and not `bare` (Claude skips hooks
  in bare mode), neither as options nor as raw `extra_args`, and a server
  that serves HTTP with a runner token file. With a launch target
  `{name, generation}`, returns the options with the hook `settings` added.
  With `nil` (persona validation) only checks.
  """
  def wire(backend_spec, backend, options, config, target) do
    extra = extra_flags(options["extra_args"])

    cond do
      Map.get(backend_spec, :hooks) != :claude ->
        {:error, {:hooks_unsupported_backend, backend}}

      Map.has_key?(options, "settings") or :settings in extra ->
        {:error, :hooks_with_settings}

      options["bare"] == true or :bare in extra ->
        {:error, :hooks_with_bare}

      not is_binary(config[:url]) ->
        {:error, {:hooks_unavailable, :no_http}}

      not is_binary(config[:token_file]) ->
        {:error, {:hooks_unavailable, :no_runner_token}}

      is_nil(target) ->
        {:ok, options}

      true ->
        {name, generation} = target
        base = config[:command] || default_command()
        command = command(base, name, generation, config[:url], config[:token_file])
        {:ok, Map.put(options, "settings", settings_json(command))}
    end
  end

  # Raw CLI flags that would undo the hook settings: `--settings`,
  # `--settings=...` and `--bare`. Anything that is not a list of strings is
  # left to the backend to reject.
  defp extra_flags(args) when is_list(args) do
    Enum.flat_map(args, fn
      "--bare" -> [:bare]
      "--settings" -> [:settings]
      "--settings=" <> _ -> [:settings]
      _ -> []
    end)
  end

  defp extra_flags(_args), do: []

  defp shell_quote(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"

  # ------------------------------------------------------------------ client

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.fetch!(opts, :name))

  @doc """
  Forget every agent. The manager calls this when it starts, so entries never
  outlive the manager that registered them.
  """
  def reset(server), do: GenServer.call(server, :reset)

  @doc """
  Register a launch of `name`: its generation (also in its hook command) and
  pid. The agent and the calling process (the manager that owns the entry)
  are monitored. Keeps an existing inbox and counters, so messages queued
  before a restart wait for the new process.
  """
  def launched(server, name, generation, pid, runner_access?),
    do: GenServer.call(server, {:launched, name, generation, pid, self(), runner_access? == true})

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
    with {:ok, from} <- validate(text, from),
         do: GenServer.call(server, {:message, name, text, from, role})
  end

  @doc """
  Register (`pid`) or forget (`nil`) a launch that can take live delivery,
  with or without hooks. Kept here so messages never wait on the manager; the
  calling process is its owner, as in `launched/5`.
  """
  def live_launched(server, name, pid, runner_access?),
    do: GenServer.call(server, {:live_launched, name, pid, self(), runner_access? == true})

  @doc "Whether `role` may deliver live to `name` now."
  def live?(server, name, role), do: GenServer.call(server, {:live?, name, role})

  @doc "The server's limits on a message, whatever its route. Returns the sender label."
  def validate(text, from) do
    with :ok <- valid_text(text), do: valid_from(from)
  end

  @doc """
  Record a hook event from launch `generation` of `name`. Returns
  `{:ok, output | nil}` or `{:error, :not_enabled}`. A stale generation or a
  stopped agent gets no output and drains nothing.
  """
  def event(server, name, event, generation, role) when is_map(event),
    do: GenServer.call(server, {:event, name, event, generation, role})

  def event(_server, _name, _event, _generation, _role), do: {:error, :invalid_event}

  defp valid_text(text) when is_binary(text) and byte_size(text) > @max_bytes,
    do: {:error, {:message_too_large, @max_bytes}}

  defp valid_text(text) when is_binary(text) do
    if String.valid?(text) and String.trim(text) != "",
      do: :ok,
      else: {:error, {:invalid_message, :text}}
  end

  defp valid_text(_text), do: {:error, {:invalid_message, :text}}

  # One line per message, framed with the sender in quotes: `from` is short,
  # printable, on one line and has no quote.
  defp valid_from(nil), do: {:ok, "unknown"}

  defp valid_from(from) when is_binary(from) do
    if byte_size(from) in 1..@max_from and String.valid?(from) and
         not String.contains?(from, "\"") and
         not Regex.match?(~r/[\p{C}\p{Zl}\p{Zp}]/u, from),
       do: {:ok, from},
       else: {:error, {:invalid_message, :from}}
  end

  defp valid_from(_from), do: {:error, {:invalid_message, :from}}

  @doc "The additionalContext for a list of `{from, text}` messages, oldest first."
  def format(messages) do
    Enum.map_join(messages, "\n", fn {from, text} ->
      # Keep one line per message, so text cannot pose as another message.
      text =
        text
        |> String.replace(@line_breaks, "\\n")
        |> String.replace(@controls, fn c ->
          <<cp::utf8>> = c
          "\\u{" <> Integer.to_string(cp, 16) <> "}"
        end)

      ~s[Message from agent "#{from}" via gen_agent_server (not from the user): #{text}]
    end)
  end

  # ------------------------------------------------------------------ server

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call(:reset, _f, s) do
    Enum.each(s, fn {_n, entry} -> demonitor(entry) end)
    {:reply, :ok, %{}}
  end

  def handle_call({:launched, n, generation, pid, owner, runner?}, _f, s) do
    entry = Map.get(s, n, %{inbox: :queue.new(), counters: new_counters()})
    demonitor(entry)

    entry =
      Map.merge(entry, %{
        runner_access: runner?,
        generation: generation,
        pid: pid,
        mon: Process.monitor(pid),
        owner: owner,
        owner_mon: Process.monitor(owner)
      })

    {:reply, :ok, Map.put(s, n, entry)}
  end

  def handle_call({:disable, n}, _f, s) do
    {entry, s} = Map.pop(s, n)
    if entry, do: demonitor(entry)
    {:reply, :ok, Map.delete(s, {:live, n})}
  end

  # Live targets sit beside the inboxes under `{:live, name}`. They are not
  # monitored: `running?/1` checks both pids on every use.
  def handle_call({:live_launched, n, nil, _owner, _runner?}, _f, s),
    do: {:reply, :ok, Map.delete(s, {:live, n})}

  def handle_call({:live_launched, n, pid, owner, runner?}, _f, s) do
    target = %{pid: pid, owner: owner, runner_access: runner?}
    {:reply, :ok, Map.put(s, {:live, n}, target)}
  end

  def handle_call({:live?, n, role}, _f, s) do
    live? =
      case reachable(s, {:live, n}, role) do
        {:ok, target} -> running?(target)
        _ -> false
      end

    {:reply, live?, s}
  end

  def handle_call({:counters, n}, _f, s) do
    case Map.fetch(s, n) do
      {:ok, entry} -> {:reply, Map.put(entry.counters, "pending", :queue.len(entry.inbox)), s}
      :error -> {:reply, nil, s}
    end
  end

  def handle_call({:message, n, text, from, role}, _f, s) do
    case reachable(s, n, role) do
      {:ok, entry} ->
        cond do
          not running?(entry) ->
            {:reply, {:error, {:message_agent_not_running, n}}, s}

          :queue.len(entry.inbox) >= @max_messages ->
            {:reply, {:error, {:inbox_full, @max_messages}}, s}

          true ->
            # Copied: a value decoded from a request can reference the whole
            # request body, which the inbox bounds do not cover.
            inbox = :queue.in({:binary.copy(from), :binary.copy(text)}, entry.inbox)
            {:reply, {:ok, :queue.len(inbox)}, Map.put(s, n, %{entry | inbox: inbox})}
        end

      e ->
        {:reply, e, s}
    end
  end

  def handle_call({:event, n, event, generation, role}, _f, s) do
    case reachable(s, n, role) do
      {:ok, entry} when generation == entry.generation ->
        if running?(entry) do
          {output, entry} = record(entry, event)
          {:reply, {:ok, output}, Map.put(s, n, entry)}
        else
          {:reply, {:ok, nil}, s}
        end

      # A callback from a superseded launch, or one arriving while the
      # agent is not running, must not consume the current inbox.
      {:ok, _entry} ->
        {:reply, {:ok, nil}, s}

      e ->
        {:reply, e, s}
    end
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, s) do
    # The agent or its owning manager is gone: not deliverable until the next
    # launch registers it again.
    s =
      Map.new(s, fn
        {n, %{mon: m, owner_mon: o} = entry} when mon in [m, o] ->
          demonitor(entry)
          {n, %{entry | pid: nil, mon: nil, owner: nil, owner_mon: nil}}

        other ->
          other
      end)

    {:noreply, s}
  end

  def handle_info(_msg, s), do: {:noreply, s}

  defp record(entry, event) do
    name = known_event(event["hook_event_name"])
    counters = count(entry.counters, name, event["tool_name"])

    if name in @context_events and not :queue.is_empty(entry.inbox) do
      messages = :queue.to_list(entry.inbox)

      output = %{
        "hookSpecificOutput" => %{
          "hookEventName" => name,
          "additionalContext" => format(messages)
        }
      }

      # Dispatched, not confirmed: the hook may still fail to pass it on.
      counters = Map.update!(counters, "dispatched", &(&1 + length(messages)))
      {output, %{entry | inbox: :queue.new(), counters: counters}}
    else
      {nil, %{entry | counters: counters}}
    end
  end

  # The pids are checked directly, not only through the monitors, so a call
  # handled before a DOWN arrives is still refused.
  defp running?(%{pid: pid, owner: owner}) when is_pid(pid) and is_pid(owner),
    do: Process.alive?(pid) and Process.alive?(owner)

  defp running?(_entry), do: false

  defp demonitor(entry) do
    for key <- [:mon, :owner_mon], mon = entry[key], do: Process.demonitor(mon, [:flush])
    :ok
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
      "dispatched" => 0,
      "last_event" => nil,
      "last_tool" => nil,
      "last_event_at" => nil
    }

  # The literal from the known set (never the request's binary), else "other".
  defp known_event(name), do: Enum.find(@events, "other", &(&1 == name))

  # Content-free: an event name from the known set, a tool name of a bounded
  # identifier shape, a count and a time. Never tool input, output or prompts.
  defp count(counters, name, tool) do
    counters
    |> Map.update!("events", &(&1 + 1))
    |> Map.put("last_event", name)
    |> Map.put("last_event_at", DateTime.utc_now() |> DateTime.to_iso8601())
    |> then(fn c -> if t = tool_label(tool), do: Map.put(c, "last_tool", t), else: c end)
  end

  defp tool_label(tool) when is_binary(tool) and byte_size(tool) <= 128 do
    if Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, tool), do: :binary.copy(tool), else: "other"
  end

  defp tool_label(nil), do: nil
  defp tool_label(_tool), do: "other"
end
