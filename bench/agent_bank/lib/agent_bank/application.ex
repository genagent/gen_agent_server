defmodule AgentBank.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AgentBank.Registry},
      AgentBank.Store,
      AgentBank.Tmux,
      {DynamicSupervisor, name: AgentBank.AgentSupervisor, strategy: :one_for_one},
      AgentBank.Socket
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: AgentBank.Supervisor)
  end
end
