defmodule GenAgentServer.MCP.References do
  @moduledoc """
  Human/agent-readable option references, served by the options_reference
  tool. Built from the backend's own `GenAgent.Backend.options_schema/1`, so
  the reference cannot drift from what the backend accepts. Options the runner
  rejects (`GenAgentServer.Backends.reserved/1`: internal options and a
  registration's explicit `reserved` keys) are not listed.
  """

  alias GenAgentServer.Backends

  @doc "Option name => description for a backend spec (`nil` for an unknown backend)."
  def get(nil), do: no_reference()

  def get(spec) do
    case Backends.schema(spec) do
      nil ->
        no_reference()

      schema ->
        reserved = Backends.reserved(spec)

        schema
        |> Enum.reject(fn {key, option} ->
          option[:internal] == true or Atom.to_string(key) in reserved
        end)
        |> Map.new(fn {key, option} -> {Atom.to_string(key), describe(option)} end)
        |> Map.put(
          "watchdog_ms",
          "server option, any backend: per-turn deadline in ms or \"infinity\"; " <>
            "admin only (not settable with runner access)"
        )
        |> Map.put(
          "hooks",
          "server option, experimental, claude only: true delivers agent_message messages at the agent's next " <>
            "tool call or prompt through provider hooks; needs an HTTP server with a runner token file and " <>
            "runner_access: true (so run with a hooks persona works only from a runner client), and cannot be " <>
            "combined with settings or bare, as options or in extra_args; admin only"
        )
        |> Map.put(
          "_note",
          "Unknown keys are rejected. Option values given as strings are converted to atoms where the type says atom."
        )
    end
  end

  defp no_reference do
    %{
      "_note" => "No reference for this backend; options pass through to its start_session/1."
    }
  end

  defp describe(option) do
    [type(option), option[:doc], flags(option)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  # Every member of a union is shown; `:atom` is replaced by its enum values.
  defp type(%{type: types} = option) do
    values = option[:values]

    names =
      types
      |> List.wrap()
      |> Enum.flat_map(fn
        :atom when is_list(values) and values != [] -> Enum.map(values, &Atom.to_string/1)
        other -> [type_name(other)]
      end)

    "(" <> Enum.join(names, " | ") <> ")"
  end

  defp type_name(:string_pairs), do: "[[name, value]]"
  defp type_name(:list), do: "list"
  defp type_name(:map), do: "object"
  defp type_name(other), do: Atom.to_string(other)

  defp flags(option) do
    flags = [
      option[:sensitive] && "sensitive",
      option[:secret] && "secret",
      option[:nullable] && "nullable"
    ]

    case Enum.filter(flags, & &1) do
      [] -> nil
      flags -> "[" <> Enum.join(flags, ", ") <> "]"
    end
  end

  # Reference text with quoted option names.
  # credo:disable-for-lines:20 Credo.Check.Readability.StringSigils
  def layering do
    "Agents resolve base options <- base per-backend defaults <- persona.options <- agent.options (later wins; null unsets a key). " <>
      "\"backend\" is a top-level persona/agent field, not an option. Switching backend starts a new session. " <>
      "Server option for any backend (admin only): \"watchdog_ms\" (per-turn deadline in ms, default 600000, or \"infinity\"). " <>
      "Experimental server option for claude (admin only): \"hooks\": true (agent_message reaches the running agent at its next tool call or prompt). " <>
      "Clients with runner access (HTTP runner token) can read, run, submit, wait, cancel and notify using existing personas and agents, " <>
      "but cannot create, update or delete personas or agents. Their run must name a persona (no backend override) and may set only " <>
      "described options not marked [sensitive], internal or secret; backends without an option schema accept no overrides. " <>
      "They can submit to, notify and cancel jobs on only agents with runner_access (plus their own run agents; a runner-accessible agent shares its conversation with everyone who submits to it). " <>
      "Their reads list only those agents, redact those options' values, show full job details only for jobs a runner created, and give job errors as server-defined codes, never backend error text. " <>
      "Runner clients share one principal (they can see and notify each other's run agents); this is defense in depth, not a hard boundary. " <>
      "A runner-created job queued when runner_access is revoked fails with not_permitted."
  end
end
