defmodule GenAgentServer.FakeLiveBackend do
  @moduledoc false
  # FakeBackend plus deliver/3. The text picks the result, and every call is
  # reported to the process registered as :live_sink.
  @behaviour GenAgent.Backend
  alias GenAgentServer.FakeBackend

  # `settings` is what the server sets for hooks agents.
  @impl true
  def options_schema,
    do: Keyword.put(FakeBackend.options_schema(), :settings, %{type: :string, doc: "hooks"})

  @impl true
  def start_session(opts), do: FakeBackend.start_session(Keyword.delete(opts, :settings))
  @impl true
  defdelegate resume_session(session_id, opts), to: FakeBackend
  @impl true
  defdelegate prompt(session, prompt), to: FakeBackend
  @impl true
  defdelegate update_session(session, data), to: FakeBackend
  @impl true
  defdelegate terminate_session(session), to: FakeBackend

  @impl true
  def deliver(_session, text, opts) do
    send(:live_sink, {:deliver, text, opts[:mode], opts[:from]})
    result(text)
  end

  defp result("unsupported"), do: {:error, :unsupported}
  defp result("old-cli"), do: {:error, {:unsupported, {:cli_version, "1", "2"}}}
  defp result("no-session"), do: {:error, :no_active_session}
  defp result("busy"), do: {:error, :deliver_busy}
  defp result("failed"), do: {:error, {:inject_failed, "SECRET-DETAIL"}}
  defp result("bad-text"), do: {:error, :invalid_text}
  defp result("bad-from"), do: {:error, {:invalid_from, "x"}}
  defp result("crash"), do: raise("SECRET-DETAIL")
  defp result(_), do: {:ok, %{accepted: true}}
end
