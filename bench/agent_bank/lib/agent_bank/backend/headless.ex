defmodule AgentBank.Backend.Headless do
  @moduledoc """
  One CLI process per turn: `claude -p` (`--session-id`, then `--resume`)
  and `codex exec` (then `codex exec resume`). No process between turns.

  stdin is `/dev/null`: `codex exec` waits for more input until stdin
  closes. Approvals arrive through the `PermissionRequest` hook, which posts
  to the bank socket and blocks until `respond/3`.
  """
  @behaviour AgentBank.Backend

  alias AgentBank.{Backend, CliEnv}

  @impl true
  def init(spec, ctx) do
    st = %{
      spec: spec,
      ctx: ctx,
      port: nil,
      os_pid: nil,
      session_id: nil,
      transcript: nil,
      turns: 0,
      stdout: "",
      requests: %{},
      exits: []
    }

    case spec.provider do
      :claude ->
        sid = uuid4()
        {:ok, %{st | session_id: sid}}

      :codex ->
        with :ok <- CliEnv.ensure_codex_hooks(), do: {:ok, st}
    end
  end

  @impl true
  def dispatch(%{port: nil} = st, text) do
    {exe, args, env} = command(st, text)

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", ~s(exec "$0" "$@" </dev/null), exe | args],
        cd: st.spec.cwd,
        env:
          Enum.map(env, fn {k, v} -> {to_charlist(k), if(v, do: to_charlist(v), else: false)} end)
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {:ok, %{st | port: port, os_pid: os_pid, stdout: "", turns: st.turns + 1}}
  end

  def dispatch(st, _text), do: {:error, :busy, st}

  defp command(%{spec: %{provider: :claude} = spec} = st, text) do
    settings = CliEnv.claude_settings(st.ctx)
    mcp = JSON.encode!(%{"mcpServers" => %{"bank" => Backend.mcp_server(st.ctx)}})

    session =
      if st.turns == 0, do: ["--session-id", st.session_id], else: ["--resume", st.session_id]

    args =
      ["-p"] ++
        session ++
        flag("--model", spec.model) ++
        flag("--effort", spec.effort) ++
        CliEnv.claude_permission_args(spec) ++
        [
          "--setting-sources=",
          "--settings",
          settings,
          "--strict-mcp-config",
          "--mcp-config",
          mcp,
          "--output-format",
          "json",
          "--",
          text
        ]

    {CliEnv.find!("claude"), args, CliEnv.claude_env(st.ctx)}
  end

  defp command(%{spec: %{provider: :codex} = spec} = st, text) do
    head = if st.session_id, do: ["exec", "resume", st.session_id], else: ["exec"]

    args =
      head ++
        ["--skip-git-repo-check", "--dangerously-bypass-hook-trust", "--json"] ++
        flag("-m", spec.model) ++
        CliEnv.codex_config_args(spec, st.ctx) ++
        [text]

    {CliEnv.find!("codex"), args, CliEnv.codex_env(st.ctx)}
  end

  defp flag(_name, nil), do: []
  defp flag(name, v), do: [name, to_string(v)]

  @impl true
  def transcript(%{transcript: t}) when is_binary(t), do: t

  def transcript(%{spec: %{provider: :claude} = spec, session_id: sid}),
    do: CliEnv.claude_transcript(spec.cwd, sid)

  def transcript(%{spec: %{provider: :codex}, session_id: sid}) when is_binary(sid),
    do: CliEnv.codex_transcript(sid)

  def transcript(_), do: nil

  # claude -p writes no turn_duration; stop_hook_summary is its last record.
  @impl true
  def closing(%{spec: %{provider: :claude}}),
    do: [:stop_hook_summary, :turn_duration, :interrupted, :api_error]

  def closing(%{spec: %{provider: :codex}}), do: [:task_complete, :turn_aborted]

  @impl true
  def ready?(%{port: port}), do: port == nil

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = st) do
    st = %{st | stdout: st.stdout <> data}
    {:ok, codex_thread(st), []}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = st) do
    st = codex_thread(st)
    st = %{st | port: nil, os_pid: nil, exits: [status | st.exits]}
    {:ok, st, [{:exited, %{status: status, output: String.slice(st.stdout, -2000, 2000)}}]}
  end

  def handle_info({:bank_hook, conn, ref, "PermissionRequest", p}, st) do
    rid = "r-" <> Integer.to_string(System.unique_integer([:positive]))
    st = %{st | requests: Map.put(st.requests, rid, {conn, ref})}
    {:ok, st, [{:request, rid, %{tool: p["tool_name"], input: p["tool_input"] || %{}}}]}
  end

  def handle_info({:bank_hook, conn, ref, "SessionStart", p}, st) do
    send(conn, {:bank_reply, ref, ""})

    st =
      %{st | session_id: st.session_id || p["session_id"]}
      |> then(
        &if(is_binary(p["transcript_path"]),
          do: %{&1 | transcript: p["transcript_path"]},
          else: &1
        )
      )

    {:ok, st, if(st.transcript, do: [{:transcript, st.transcript}], else: [])}
  end

  def handle_info({:bank_hook, conn, ref, _event, _p}, st) do
    send(conn, {:bank_reply, ref, ""})
    {:ok, st, []}
  end

  def handle_info(_, _), do: :unknown

  # codex exec --json prints thread.started with the session id first.
  defp codex_thread(%{spec: %{provider: :codex}, session_id: nil, stdout: out} = st) do
    case Regex.run(~r/"type":"thread\.started","thread_id":"([0-9a-f-]+)"/, out) do
      [_, tid] -> %{st | session_id: tid}
      _ -> st
    end
  end

  defp codex_thread(st), do: st

  @impl true
  def respond(st, rid, decision) do
    case Map.pop(st.requests, rid) do
      {nil, _} ->
        {:error, :stale}

      {{conn, ref}, rest} ->
        send(conn, {:bank_reply, ref, CliEnv.permission_output(st.spec.provider, decision)})
        {:ok, %{st | requests: rest}}
    end
  end

  @impl true
  def set(st, model, effort) do
    spec = %{st.spec | model: model || st.spec.model, effort: effort || st.spec.effort}
    {:ok, %{st | spec: spec}}
  end

  @impl true
  def interrupt(%{os_pid: nil} = st), do: st

  def interrupt(%{os_pid: pid} = st) do
    System.cmd("kill", ["-INT", Integer.to_string(pid)])
    st
  end

  @impl true
  def kill(%{os_pid: nil} = st), do: st

  def kill(%{os_pid: pid} = st) do
    System.cmd("kill", ["-KILL", Integer.to_string(pid)])
    st
  end

  @impl true
  def stop(st) do
    _ = kill(st)
    :ok
  end

  @impl true
  def session_id(st), do: st.session_id

  defp uuid4 do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u::128>> = <<a::48, 4::4, b::12, 2::2, c::62>>
    hex = u |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")
    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end
end
