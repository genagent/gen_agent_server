defmodule GenAgentServer.Agent do
  @moduledoc false
  # GenAgent callback module for every managed agent. Behaviour lives in the
  # persona's backend options; this module only reports session ids so the
  # manager can persist them, and turns notify events into turns.
  use GenAgent

  @impl true
  def init_agent(opts) do
    {:ok, Keyword.fetch!(opts, :backend_opts),
     %{
       agent: Keyword.fetch!(opts, :agent_name),
       manager: Keyword.fetch!(opts, :manager),
       backend: Keyword.fetch!(opts, :backend_name),
       turns: 0
     }}
  end

  @impl true
  def handle_response(_ref, response, s) do
    if is_binary(response.session_id),
      do: send(s.manager, {:session, s.agent, s.backend, response.session_id})

    {:noreply, %{s | turns: s.turns + 1}}
  end

  @impl true
  def handle_event(event, s) when is_binary(event),
    do: {:prompt, "External event: #{event}", s}

  def handle_event(event, s), do: {:prompt, "External event: #{inspect(event)}", s}
end
