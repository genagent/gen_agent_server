defmodule AgentBank.Tmux do
  @moduledoc "The bank's private tmux server for TUI agents, started on first use."
  use Agent

  def start_link(_), do: Agent.start_link(fn -> nil end, name: __MODULE__)

  @doc "The tmex server, started on first call."
  @spec server() :: {:ok, term()} | {:error, term()}
  def server do
    Agent.get_and_update(__MODULE__, fn
      nil ->
        case Tmex.Server.start_link(mode: :detached, name: :agent_bank_tmux) do
          {:ok, pid} -> {{:ok, pid}, pid}
          {:error, {:already_started, pid}} -> {{:ok, pid}, pid}
          {:error, _} = e -> {e, nil}
        end

      pid ->
        {{:ok, pid}, pid}
    end)
  end
end
