defmodule GenAgentServer.FakeSecretTagBackend do
  @moduledoc "The fake backend, except that `persona_tag` is a secret option here."
  @behaviour GenAgent.Backend

  @impl true
  def options_schema do
    for {key, meta} <- GenAgentServer.FakeBackend.options_schema() do
      if key == :persona_tag, do: {key, Map.put(meta, :secret, true)}, else: {key, meta}
    end
  end

  @impl true
  defdelegate start_session(opts), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate resume_session(sid, opts), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate prompt(session, prompt), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate terminate_session(session), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate reset_session(session), to: GenAgentServer.FakeBackend
end
