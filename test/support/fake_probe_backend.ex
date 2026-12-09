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

    # A backend error whose text carries a value from the options.
    case opts[:env] do
      %{"FAIL" => msg} when is_binary(msg) ->
        {:error, {:cli_failed, "cannot start: " <> msg}}

      # A backend error shaped like a server-generated option error, with a
      # private value where the option name would be.
      %{"FAIL2" => msg} when is_binary(msg) ->
        {:error, {:invalid_option, msg, :invalid}}

      # Fails while the test has flipped the switch for this value.
      %{"FAIL_WHEN" => msg} when is_binary(msg) ->
        if :persistent_term.get({__MODULE__, :fail_when, msg}, false),
          do: {:error, {:cli_failed, "switched off"}},
          else: {:ok, %{opts: opts, session_id: nil}}

      # Passes validation (the first start_session call is the probe), then
      # fails when the agent really starts, with a server-looking error.
      %{"FAIL_AT_START" => msg} when is_binary(msg) ->
        key = {__MODULE__, :calls, msg}
        n = :persistent_term.get(key, 0)
        :persistent_term.put(key, n + 1)

        if n == 0,
          do: {:ok, %{opts: opts, session_id: nil}},
          else: {:error, {:unknown_agent, msg}}

      _ ->
        {:ok, %{opts: opts, session_id: nil}}
    end
  end

  @impl true
  defdelegate prompt(session, prompt), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate terminate_session(session), to: GenAgentServer.FakeBackend
end
