defmodule GenAgentServer.FakeNoResumeBackend do
  @moduledoc "The fake backend without `resume_session/2`."
  @behaviour GenAgent.Backend

  @impl true
  defdelegate options_schema, to: GenAgentServer.FakeBackend
  @impl true
  defdelegate start_session(opts), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate prompt(session, prompt), to: GenAgentServer.FakeBackend
  @impl true
  defdelegate terminate_session(session), to: GenAgentServer.FakeBackend
end
