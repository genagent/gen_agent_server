defmodule GenAgentServer.Persona do
  @moduledoc """
  A persona is a named, reusable agent definition:

      %{"description" => "Read-only code explainer",
        "backend" => "claude",
        "options" => %{"model" => "haiku", "tools" => ["Read", "Grep"]}}

  An agent is built from layers, later ones winning:

      base  <-  persona  <-  agent overrides

  `backend` resolves the same way (default `"claude"`). A `null` option value
  in a later layer unsets that key. Options are the chosen backend's own
  option names; see `GenAgentServer.Backends`.
  """

  @doc "Merge option maps; nil values unset keys from earlier layers."
  def merge_options(layers) do
    layers
    |> Enum.reduce(%{}, fn layer, acc -> Map.merge(acc, layer || %{}) end)
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc "Resolve `{backend_name, options}` for a base, persona and agent override layer."
  def resolve(base, persona, agent) do
    backend = agent["backend"] || (persona || %{})["backend"] || base["backend"] || "claude"
    options = merge_options([base["options"], (persona || %{})["options"], agent["options"]])
    {backend, options}
  end
end
