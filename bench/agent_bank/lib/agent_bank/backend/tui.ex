defmodule AgentBank.Backend.Tui do
  @moduledoc """
  One TUI process per agent, driven through tmex_agents in a private tmux
  server: `TmexAgents.Claude` or `TmexAgents.Codex`.

  tmex_agents guards input (it types only into a known, idle screen) and
  surfaces `PermissionRequest` hooks as requests. Turn end still comes from
  the bank's own transcript reader, not from tmex_agents' result, so both
  backends are judged by the same rule.

  A model or effort change, and recovery after the pane dies, relaunch the
  TUI with `resume` on the same session id.
  """
  @behaviour AgentBank.Backend

  alias AgentBank.{Backend, CliEnv}
  alias TmexAgents.Event

  @impl true
  def init(spec, ctx) do
    with {:ok, server} <- AgentBank.Tmux.server() do
      st = %{
        spec: spec,
        ctx: ctx,
        server: server,
        agent: nil,
        info: nil,
        session_id: nil,
        transcript: nil,
        sending: nil,
        dead?: false,
        pending_text: nil,
        launches: 0,
        requests: %{}
      }

      launch(st)
    end
  end

  defp handler(%{spec: %{provider: :claude}}), do: TmexAgents.Claude
  defp handler(%{spec: %{provider: :codex}}), do: TmexAgents.Codex

  defp launch(st) do
    opts = launch_opts(st)

    case TmexAgents.start(st.server, handler(st), opts) do
      {:ok, agent} ->
        :ok = TmexAgents.subscribe(agent)
        info = TmexAgents.info(agent)

        {:ok,
         %{
           st
           | agent: agent,
             info: info,
             dead?: false,
             launches: st.launches + 1,
             session_id: info.session_id || st.session_id,
             transcript: info.session_file || st.transcript
         }}

      {:error, reason} ->
        {:error, {:tui_start, reason}}
    end
  end

  defp launch_opts(%{spec: spec} = st) do
    base = [
      cwd: spec.cwd,
      permission_requests: if(spec.approvals == :deny, do: :deny, else: :ask),
      mcp_servers: %{"bank" => Backend.mcp_server(st.ctx)},
      env: Backend.hook_env(st.ctx)
    ]

    base =
      base
      |> put_opt(:model, spec.model)
      |> put_opt(:effort, spec.effort)
      |> put_opt(:resume, st.session_id)

    case spec.provider do
      :claude ->
        base ++ [config_dir: CliEnv.claude_config_dir(), allowed_tools: CliEnv.claude_allowed()]

      :codex ->
        base ++ [codex_home: CliEnv.codex_home(), sandbox: "read-only"]
    end
  end

  defp put_opt(opts, _k, nil), do: opts
  defp put_opt(opts, k, v), do: Keyword.put(opts, k, v)

  @impl true
  # After a crash: relaunch with resume, and send once the new TUI is ready.
  # launch/1 subscribes before it reads the status, so a ready state is seen
  # either here or as a later :state event.
  def dispatch(%{dead?: true} = st, text) do
    case launch(st) do
      {:ok, %{info: %{status: :ready}} = st} -> {:ok, start_send(st, text)}
      {:ok, st} -> {:ok, %{st | pending_text: text}}
      {:error, reason} -> {:error, reason, st}
    end
  end

  def dispatch(st, text), do: {:ok, start_send(st, text)}

  defp start_send(st, text) do
    agent = st.agent
    task = Task.async(fn -> TmexAgents.send(agent, text) end)
    %{st | sending: task, pending_text: nil}
  end

  @impl true
  def transcript(st), do: st.transcript

  @impl true
  def closing(%{spec: %{provider: :claude}}), do: [:turn_duration, :interrupted, :api_error]
  def closing(%{spec: %{provider: :codex}}), do: [:task_complete, :turn_aborted]

  @impl true
  def ready?(%{pending_text: t}) when is_binary(t), do: false
  def ready?(%{dead?: true, sending: nil}), do: true

  def ready?(%{sending: nil, agent: agent}) do
    Process.alive?(agent) and TmexAgents.info(agent).status == :ready
  end

  def ready?(_), do: false

  @impl true
  def handle_info({ref, result}, %{sending: %Task{ref: ref}} = st) do
    Process.demonitor(ref, [:flush])
    st = %{st | sending: nil}

    case result do
      {:ok, _turn} -> {:ok, refresh(st), []}
      {:error, kind, reason} -> {:ok, st, [{:exited, {:send_failed, kind, reason}}]}
      {:error, reason} -> {:ok, st, [{:exited, {:send_failed, reason}}]}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{sending: %Task{ref: ref}} = st),
    do: {:ok, %{st | sending: nil}, [{:exited, {:send_crashed, reason}}]}

  def handle_info({:tmex_agents, agent, %Event{type: type, data: d}}, %{agent: agent} = st) do
    case type do
      :request ->
        req = d.request
        st = %{st | requests: Map.put(st.requests, req.id, req)}
        {:ok, st, [{:request, req.id, %{tool: req.tool, input: req.input}}]}

      :session ->
        st = refresh(st)
        {:ok, st, if(st.transcript, do: [{:transcript, st.transcript}], else: [])}

      # The pending send belongs to the turn this exit fails.
      :exited ->
        {:ok, %{st | dead?: true, pending_text: nil}, [{:exited, d}]}

      :state when d.to == :ready and is_binary(st.pending_text) ->
        {:ok, start_send(st, st.pending_text), []}

      _ ->
        {:ok, st, []}
    end
  end

  def handle_info({:tmex_agents, _old, _}, st), do: {:ok, st, []}
  def handle_info({:EXIT, _, _}, st), do: {:ok, st, []}
  def handle_info(_, _), do: :unknown

  defp refresh(st) do
    info = TmexAgents.info(st.agent)

    %{
      st
      | info: info,
        session_id: info.session_id || st.session_id,
        transcript: info.session_file || st.transcript
    }
  end

  @impl true
  def respond(st, rid, decision) do
    case Map.pop(st.requests, rid) do
      {nil, _} ->
        {:error, :stale}

      {_req, rest} ->
        d = if decision == :allow, do: :allow_once, else: :deny

        case TmexAgents.respond(st.agent, rid, d) do
          :ok -> {:ok, %{st | requests: rest}}
          other -> {:error, other}
        end
    end
  end

  # Between turns: relaunch with resume and the new flags.
  @impl true
  def set(st, model, effort) do
    spec = %{st.spec | model: model || st.spec.model, effort: effort || st.spec.effort}
    st = %{refresh(st) | spec: spec}
    _ = TmexAgents.stop(st.agent)

    case launch(%{st | agent: nil}) do
      {:ok, st} -> {:ok, st}
      {:error, _} -> {:ok, %{st | dead?: true}}
    end
  end

  # Interrupt and kill end the current turn: drop a send still waiting for
  # the relaunched TUI, so it cannot land after the turn settled.
  @impl true
  def interrupt(st) do
    _ = TmexAgents.interrupt(st.agent)
    %{st | pending_text: nil}
  end

  # A crash: kill the pane's process tree.
  @impl true
  def kill(st) do
    _ = Tmex.kill(st.info.pane)
    %{st | pending_text: nil}
  end

  @impl true
  def stop(st) do
    if st.agent && Process.alive?(st.agent), do: TmexAgents.stop(st.agent)
    :ok
  end

  @impl true
  def session_id(st), do: st.session_id
end
