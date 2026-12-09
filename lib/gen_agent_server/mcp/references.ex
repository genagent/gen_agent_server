defmodule GenAgentServer.MCP.References do
  @moduledoc """
  Human/agent-readable option references, served by the options_reference
  tool. Built from the backend's own `GenAgent.Backend.options_schema/1`, so
  the reference cannot drift from what the backend accepts. Options marked
  `internal: true` are managed by the runner or the backend and are not listed.
  """

  alias GenAgentServer.Backends

  @doc "Option name => description for a backend spec (`nil` for an unknown backend)."
  def get(nil), do: no_reference()

  def get(spec) do
    case Backends.schema(spec) do
      nil ->
        no_reference()

      schema ->
        schema
        |> Enum.reject(fn {_key, option} -> option[:internal] end)
        |> Map.new(fn {key, option} -> {Atom.to_string(key), describe(option)} end)
        |> Map.put(
          "watchdog_ms",
          "runner option, any backend: per-turn deadline in ms or \"infinity\""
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

  defp type(%{values: [_ | _] = values}),
    do: "(" <> Enum.map_join(values, " | ", &Atom.to_string/1) <> ")"

  defp type(%{type: types}) do
    "(" <> (types |> List.wrap() |> Enum.map_join(" | ", &type_name/1)) <> ")"
  end

  defp type_name(:string_pairs), do: "[[name, value]]"
  defp type_name(:list), do: "list"
  defp type_name(:map), do: "object"
  defp type_name(other), do: Atom.to_string(other)

  defp flags(option) do
    case Enum.filter([option[:sensitive] && "sensitive", option[:nullable] && "nullable"], & &1) do
      [] -> nil
      flags -> "[" <> Enum.join(flags, ", ") <> "]"
    end
  end

  def layering do
    "Agents resolve base options <- base per-backend defaults <- persona.options <- agent.options (later wins; null unsets a key). " <>
      "\"backend\" is a top-level persona/agent field, not an option. Switching backend starts a new session. " <>
      "Runner option for any backend: \"watchdog_ms\" (per-turn deadline in ms, default 600000, or \"infinity\")."
  end
end
