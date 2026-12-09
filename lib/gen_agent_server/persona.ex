defmodule GenAgentServer.Persona do
  @moduledoc """
  A persona is a named, reusable agent definition:

      %{"description" => "Read-only code explainer",
        "backend" => "claude",
        "options" => %{"model" => "haiku", "tools" => ["Read", "Grep"]}}

  An agent is built from layers, later ones winning:

      base.options  <-  base.backends[backend]  <-  persona.options  <-  agent.options

  `backend` resolves agent -> persona -> base (default `"claude"`). The base
  carries backend-neutral options (such as `working_dir`) in `"options"` and
  per-backend defaults in `"backends"`, so a Claude default like `model:
  "haiku"` never leaks into a Codex agent. A `null` option value
  in a later layer unsets that key. Options are the chosen backend's own
  option names; see `GenAgentServer.Backends`.

  A persona may set `"extends"` to the name of another persona. Its effective
  definition is the parent chain merged root-first: `"options"` merge as the
  layers above do, and `"backend"` and `"description"` are inherited unless the
  child sets them. A chain holds at most 8 personas.
  """

  @max_depth 8

  @doc """
  The effective definition of persona `name`, with its `"extends"` chain merged.
  `nil` (no persona) resolves to `nil`. Option `nil`s are kept, so that they
  still unset base keys in `resolve/3`.
  """
  def effective(_personas, nil), do: {:ok, nil}

  def effective(personas, name) do
    with {:ok, names} <- chain(personas, name) do
      {:ok, names |> Enum.map(&personas[&1]) |> Enum.reduce(%{}, &inherit/2)}
    end
  end

  @doc "Names from the root ancestor down to `name`."
  def chain(personas, name), do: chain(personas, name, [])

  # `seen` holds the descendants of `name`, nearest first.
  defp chain(personas, name, seen) do
    cond do
      name in seen ->
        {:error, {:persona_cycle, Enum.reverse(seen, [name])}}

      not Map.has_key?(personas, name) ->
        {:error, {:unknown_persona, name}}

      length(seen) >= @max_depth ->
        {:error, {:persona_chain_too_deep, Enum.reverse(seen, [name])}}

      parent = personas[name]["extends"] ->
        chain(personas, parent, [name | seen])

      true ->
        {:ok, [name | seen]}
    end
  end

  defp inherit(child, parent) do
    own = child |> Map.take(["backend", "description"]) |> Map.reject(fn {_k, v} -> is_nil(v) end)
    options = Map.merge(parent["options"] || %{}, child["options"] || %{})

    parent |> Map.merge(own) |> Map.put("options", options)
  end

  @doc "Merge option maps; nil values unset keys from earlier layers."
  def merge_options(layers) do
    layers
    |> Enum.reduce(%{}, fn layer, acc -> Map.merge(acc, layer || %{}) end)
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  @doc "Resolve `{backend_name, options}` for a base, persona and agent override layer."
  def resolve(base, persona, agent) do
    backend = agent["backend"] || (persona || %{})["backend"] || base["backend"] || "claude"
    per_backend = get_in(base, ["backends", backend])

    options =
      merge_options([base["options"], per_backend, (persona || %{})["options"], agent["options"]])

    {backend, options}
  end
end
