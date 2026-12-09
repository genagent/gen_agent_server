defmodule GenAgentServer.FakeProbeBackend do
  @moduledoc """
  A custom CLI-style backend: its schema has `env` (false unsets) and it has no
  `check_options/1`, so the server probes it with `start_session/1`, where a
  real CLI backend could already spawn. The env it sees is sent to the pid in
  `Application.get_env(:gen_agent_server, :probe_pid)`.
  """
  @behaviour GenAgent.Backend

  @impl true
  def options_schema, do: [env: %{type: :map, sensitive: true, doc: "false unsets"}]

  @impl true
  def start_session(opts) do
    if pid = Application.get_env(:gen_agent_server, :probe_pid),
      do: send(pid, {:probe_env, opts[:env]})

    {:ok, %{opts: opts, session_id: nil}}
  end

  @impl true
  defdelegate prompt(session, prompt), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate terminate_session(session), to: GenAgentServer.FakeBackend
end
