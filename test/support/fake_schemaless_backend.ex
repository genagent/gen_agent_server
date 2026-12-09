defmodule GenAgentServer.FakeSchemalessBackend do
  @moduledoc "A custom backend that describes no options: only `start_session/1` validates."
  @behaviour GenAgent.Backend

  @impl true
  def start_session(opts) do
    if Keyword.keys(opts) -- [:mode, :persona_tag] == [],
      do: {:ok, %{opts: opts, session_id: nil}},
      else: {:error, :bad_opts}
  end

  @impl true
  defdelegate prompt(session, prompt), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate terminate_session(session), to: GenAgentServer.FakeBackend
end
