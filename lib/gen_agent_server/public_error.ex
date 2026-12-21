defmodule GenAgentServer.PublicError do
  @moduledoc false

  @ansi ~r/(?:\e\[|\x{009B})[0-?]*[ -\/]*[@-~]|(?:\e\]|\x{009D})[^\a\e\x{009C}]*(?:\a|\e\\|\x{009C}|$)|\e[P^_X][^\e]*(?:\e\\|$)|\e[ -\/]*[0-~]/u
  @controls ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u
  @authorization ~r/\b(Bearer|Basic)\s+(?:"[^"]*(?:"|$)|'[^']*(?:'|$)|[^\s"'<>;,]+)/iu
  @query_secret ~r/\b((?:[a-z0-9]+[_-])*(?:key|token|secret)=)(?:"[^"]*(?:"|$)|'[^']*(?:'|$)|[^&#\s"'<>]*)/iu
  @key_token ~r/\b(?:sk-[\w*-]+|(?:sk_|pk_live_|key[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AIza|AKIA)[\w*-]{6,})/iu

  def info(%GenAgent.Backend.Error{} = error) do
    %{
      "provider" => label(error.provider),
      "kind" => label(error.kind),
      "retryable" => error.retryable? == true,
      "status" => if(is_integer(error.status), do: error.status)
    }
  end

  def info(:cwd_missing), do: %{"kind" => "cwd_missing"}
  def info(_reason), do: nil

  def describe(:invalid_wait_ids), do: "job_ids must contain 1 to 32 nonempty strings"
  def describe(:invalid_wait_mode), do: "mode must be any or all"
  def describe(:invalid_wait_timeout), do: "wait timeout must be an integer from 0 to 600000 ms"
  def describe(:invalid_cursor), do: "invalid cursor"
  def describe(:invalid_limit), do: "invalid limit"

  def describe(:history_disabled), do: "local session history is disabled"
  def describe(:invalid_history_provider), do: "history provider must be claude or codex"
  def describe(:invalid_history_project), do: "history project must be an absolute directory"
  def describe(:invalid_history_limit), do: "history limit must be an integer from 1 to 100"

  def describe({:history_unavailable, provider}) when provider in ["claude", "codex"],
    do: "history source unavailable: " <> provider

  def describe(%GenAgent.Backend.Error{kind: :session_not_found}),
    do: "the stored session no longer exists; the next turn starts a fresh session"

  def describe(%GenAgent.Backend.Error{} = error) do
    case message(error.message) do
      text when text not in [nil, ""] -> text
      _ -> message("#{label(error.provider)}: #{label(error.kind)}")
    end
  end

  # Provider hooks (experimental): the server's own errors, no backend text.
  def describe({:hooks_unsupported_backend, backend}),
    do:
      "the hooks option is supported only for the claude backend so far, not #{inspect(label(backend))}"

  def describe(:hooks_with_settings),
    do:
      "the hooks option cannot be combined with the settings option or --settings in extra_args yet: the server provides settings for hooks"

  def describe({:hooks_unavailable, :no_http}),
    do:
      "the hooks option needs the server to serve HTTP (mix gen_agent_server.serve --http): hooks call back over HTTP"

  def describe({:hooks_unavailable, :no_runner_token}),
    do:
      "the hooks option needs a runner token file (--runner-token-file): hooks authenticate with the runner token"

  def describe(:hooks_with_bare),
    do:
      "the hooks option cannot be combined with bare: true or --bare in extra_args: Claude skips hooks in bare mode"

  def describe({:message_agent_not_running, agent}),
    do:
      "agent #{inspect(label(agent))} is not running (crashed or stopped); messages are queued only for a running agent"

  def describe(:hooks_require_runner_access),
    do:
      "the hooks option requires runner_access: true: hooks call back with the runner token, which reaches only such agents"

  def describe({:hooks_not_enabled, agent}),
    do:
      "agent #{inspect(label(agent))} does not have hooks enabled; use submit (a new prompt) or agent_notify (an event) instead"

  def describe({:delivery_failed, agent, :not_live}) do
    "agent #{inspect(label(agent))}: the running turn cannot take an answer now, and an " <>
      "answer with expected_question is never queued; it was not sent, so try again when " <>
      "the task's job has finished (delivery_failed: not_live)"
  end

  def describe({:delivery_failed, agent, kind}) do
    "live delivery to agent #{inspect(label(agent))} failed: #{delivery_failure(kind)}. " <>
      "No other route was tried, so the message is never delivered twice"
  end

  def describe({:inbox_full, max}) when is_integer(max),
    do:
      "the agent's message inbox is full (#{max} messages); messages are delivered at its next tool call or prompt"

  def describe({:message_too_large, max}) when is_integer(max),
    do: "message text is longer than #{max} bytes"

  def describe({:invalid_message, :text}), do: "message text must be non-empty UTF-8"

  def describe({:invalid_labels, :not_an_object}),
    do: "labels must be an object of string keys and string values"

  def describe({:invalid_labels, :too_many}),
    do: "too many labels: an agent carries at most #{GenAgentServer.Labels.max_labels()}"

  def describe({:invalid_labels, {:key, key}}) when is_binary(key),
    do:
      "invalid label key #{inspect(label(key))}: 1 to 63 of A-Z a-z 0-9 . _ : / -, starting with a letter or digit"

  def describe({:invalid_labels, {:key, _key}}), do: "label keys must be strings"

  def describe({:invalid_labels, {:value, key}}),
    do:
      "invalid value for label #{inspect(label(key))}: a string of at most #{GenAgentServer.Labels.max_value_bytes()} bytes without control characters"

  def describe({:invalid_parent_job, :unknown}),
    do: "parent_job is not a job this client can see (invalid_parent_job)"

  def describe({:invalid_parent_job, :not_session_job}),
    do:
      "parent_job is not the job this principal's session agent is running; leave it out to use that job (invalid_parent_job)"

  def describe({:invalid_parent_job, :not_running}),
    do: "parent_job is not running: only a running job can delegate (invalid_parent_job)"

  def describe({:delegation_limit, :depth, max}),
    do:
      "delegation limit reached: chains of delegated jobs may be at most #{max} deep (delegation_limit)"

  def describe({:delegation_limit, :children, max}),
    do: "delegation limit reached: one job may delegate at most #{max} jobs (delegation_limit)"

  def describe({:invalid_message, :from}),
    do: "from must be 1 to 64 bytes of printable text without double quotes"

  def describe(:invalid_event), do: "event must be an object"

  # Tasks (experimental): messages the server wrote, never values from callers.
  def describe(:tasks_disabled),
    do:
      "tasks are not enabled: start the server with a task store (--task-state PATH or GEN_AGENT_SERVER_TASK_STATE)"

  def describe({:unknown_task, id}), do: "unknown task #{inspect(label(id))}"

  def describe(:job_store_unavailable),
    do: "the job could not be saved, so it was not accepted (job_store_unavailable)"

  def describe(:server_unavailable),
    do: "the server did not answer in time; the outcome is unknown, so check before retrying"

  def describe(:task_closed), do: "the task is closed and accepts no further changes"

  def describe(:question_changed),
    do: "the task's question is no longer the expected one; nothing was sent (question_changed)"

  def describe({:invalid_task, message}) when is_binary(message), do: message

  def describe(:idempotency_conflict),
    do: "idempotency_key was already used with a different request"

  def describe({:task_store_failed, _}), do: "the task store failed; the change was not saved"

  def describe(reason) when is_atom(reason) or is_binary(reason), do: label(reason)

  def describe({:interrupt, {kind, reason}}) when is_atom(kind) and is_atom(reason),
    do: message("interrupt: #{kind}: #{reason}")

  def describe({kind, reason}) when is_atom(kind) and is_atom(reason),
    do: message("#{kind}: #{reason}")

  # A backend message carried next to its kind, for example a CLI's stderr.
  def describe({kind, message}) when is_atom(kind) and is_binary(message),
    do: message("#{kind}: #{message}")

  def describe({kind, _}) when is_atom(kind), do: label(kind)
  def describe({kind, _, _}) when is_atom(kind), do: label(kind)
  def describe(%{__struct__: module}) when is_atom(module), do: label(module)
  def describe(_reason), do: "operation failed"

  defp delivery_failure(:deliver_busy),
    do: "too many deliveries are pending; it was not sent, so try again later"

  defp delivery_failure(:invalid_text), do: "the backend rejected the text; it was not sent"
  defp delivery_failure(:invalid_from), do: "the backend rejected from; it was not sent"

  defp delivery_failure(:no_session) do
    "the agent has no session yet (it starts with its first prompt); it was not sent, so use submit"
  end

  defp delivery_failure(:halted), do: "the agent is halted; it was not sent"

  defp delivery_failure(:not_found), do: "the agent stopped; it was not sent"

  defp delivery_failure(_unknown),
    do: "the outcome is unknown (it may or may not have arrived), so do not resend blindly"

  def label(value) when is_atom(value) or is_binary(value), do: message(to_string(value))
  def label(_value), do: "unknown"

  def log_label(value), do: inspect(label(value))

  defp message(value) when is_binary(value) do
    value
    |> String.replace_invalid("")
    |> String.replace(@ansi, "")
    |> String.replace(~r/[\t\r\n]+/, " ")
    |> String.replace(@controls, "")
    |> String.replace(@authorization, "\\1 [redacted]")
    |> String.replace(@query_secret, "\\1[redacted]")
    |> String.replace(@key_token, "[redacted]")
    |> limit()
  end

  defp message(_value), do: nil

  defp limit(value) do
    value |> binary_part(0, min(byte_size(value), 256)) |> String.replace_invalid("")
  end
end
