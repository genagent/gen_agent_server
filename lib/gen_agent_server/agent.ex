defmodule GenAgentServer.Agent do
  @moduledoc false
  # GenAgent callback module for every managed agent. Behaviour lives in the
  # persona's backend options. This module checks the launch directory before
  # each turn, reports session ids to the manager for persistence, and turns
  # notify events into prompts. Every report
  # carries the launch token of this process, so the manager can ignore a late
  # report from an agent it has since replaced.
  use GenAgent

  @impl true
  def init_agent(opts) do
    backend_opts = Keyword.fetch!(opts, :backend_opts)

    {:ok, backend_opts,
     %{
       agent: Keyword.fetch!(opts, :agent_name),
       manager: Keyword.fetch!(opts, :manager),
       backend: Keyword.fetch!(opts, :backend_name),
       launch: Keyword.fetch!(opts, :launch),
       working_dir: Keyword.get(backend_opts, :working_dir, backend_opts[:cwd]),
       turns: 0
     }}
  end

  # Jobs maps :pre_turn_skipped to :cwd_missing. Keep this the only skip
  # condition until GenAgent supports a reason on the skip return value.
  @impl true
  def pre_turn(prompt, s) do
    if cwd_exists(s.working_dir) == false,
      do: {:skip, s},
      else: {:ok, prompt, s}
  end

  def cwd_exists(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, stat} -> stat.type == :directory
      {:error, reason} when reason in [:enoent, :enotdir, :badarg] -> false
      {:error, _} -> nil
    end
  end

  def cwd_exists(_path), do: nil

  @impl true
  def handle_response(_ref, response, s) do
    if is_binary(response.session_id), do: report(s, response.session_id)
    {:noreply, %{s | turns: s.turns + 1}}
  end

  # Runs in the prompt task for every backend event. The session id arrives on
  # the :session event before the turn ends, so hand it to the manager at once:
  # state returned here is lost if the turn is interrupted, times out or crashes,
  # and the manager persists it so the next launch resumes this conversation.
  @impl true
  def handle_stream_event(%GenAgent.Event{kind: :session, data: %{session_id: sid}}, s)
      when is_binary(sid) and sid != "" do
    report(s, sid)
    s
  end

  def handle_stream_event(_event, s), do: s

  defp report(s, sid), do: send(s.manager, {:session, s.agent, s.backend, s.launch, sid})

  # A turn whose session no longer exists: core resets its own backend session;
  # tell the manager so the persisted id is cleared right away. The prompt is
  # not resubmitted.
  @impl true
  def handle_error(_ref, reason, s) do
    # Only a normalized error that names the missing id can clear a stored id.
    if sid = GenAgentServer.Backends.missing_session_id(reason),
      do: send(s.manager, {:session_missing, s.agent, s.backend, s.launch, sid})

    {:noreply, s}
  end

  @impl true
  def handle_event(event, s) when is_binary(event),
    do: {:prompt, "External event: #{event}", s}

  def handle_event(event, s), do: {:prompt, "External event: #{inspect(event)}", s}
end
