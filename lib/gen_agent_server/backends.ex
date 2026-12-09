defmodule GenAgentServer.Backends do
  @moduledoc """
  Maps backend names used in personas (`"claude"`, `"codex"`, ...) to
  `GenAgent.Backend` modules, and describes how JSON option values convert to
  the terms each backend expects.

  Built-ins are registered only when their package is installed. Add or
  replace backends with the `:backends` option:

      backends: %{"fake" => %{module: MyFakeBackend, atom_values: ["mode"]}}

  Validation is delegated to the backend's own `start_session/1`, which for
  the CLI backends checks options without spawning anything.
  """

  @builtin %{
    "claude" => %{
      module: GenAgent.Backends.Claude,
      atom_values: ~w(permission_mode effort hermetic binary input_format output_format),
      reserved: ~w(resume session_id continue_session no_session_persistence fork_session
                   output_format input_format include_partial_messages stream_fn)
    },
    "codex" => %{
      module: GenAgent.Backends.Codex,
      atom_values: ~w(sandbox approval_policy response_text),
      reserved: ~w(exec_fn session_id resume thread_id ephemeral)
    }
  }

  @type spec :: %{module: module(), atom_values: [String.t()], reserved: [String.t()]}

  @doc "Built-in backends whose modules are available, merged with `extra`."
  @spec registry(map()) :: %{String.t() => spec()}
  def registry(extra \\ %{}) do
    @builtin
    |> Map.filter(fn {_name, %{module: mod}} -> Code.ensure_loaded?(mod) end)
    |> Map.merge(Map.new(extra, fn {name, spec} -> {name, normalize(spec)} end))
  end

  defp normalize(mod) when is_atom(mod), do: %{module: mod, atom_values: [], reserved: []}
  defp normalize(%{module: _} = spec), do: Map.merge(%{atom_values: [], reserved: []}, spec)

  @doc "Router-managed keys plus backend-specific reserved keys."
  def reserved(spec), do: ["backend" | spec.reserved]

  @doc """
  Convert string-keyed JSON options into a backend keyword list. Keys must be
  atoms the backend already knows (no atom creation from client input).
  """
  @spec to_opts(spec(), map()) :: {:ok, keyword()} | {:error, term()}
  def to_opts(spec, map) when is_map(map) do
    # Option atoms exist only once the backend (and what it references) is loaded.
    Code.ensure_loaded(spec.module)
    reserved = reserved(spec)

    Enum.reduce_while(map, {:ok, []}, fn {k, v}, {:ok, acc} ->
      cond do
        k in reserved ->
          {:halt, {:error, {:reserved_option, k}}}

        true ->
          case existing_atom(k) do
            {:ok, key} -> {:cont, {:ok, [{key, value(spec, k, v)} | acc]}}
            :error -> {:halt, {:error, {:unknown_option, k}}}
          end
      end
    end)
  end

  @doc "Convert and validate with the backend's own option checks."
  @spec validate(spec(), map()) :: {:ok, keyword()} | {:error, term()}
  def validate(spec, map) do
    with {:ok, opts} <- to_opts(spec, map) do
      case spec.module.start_session(opts) do
        {:ok, session} ->
          _ = maybe_terminate(spec.module, session)
          {:ok, opts}

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, {:invalid_options, other}}
      end
    end
  end

  @doc false
  def redact_options(spec, options) when is_map(options) do
    schema = if spec, do: GenAgent.Backend.options_schema(spec.module)

    case schema do
      nil ->
        Map.new(options, fn {key, _value} -> {key, "[redacted]"} end)

      _schema ->
        # gen_agent's `sensitive` flag marks security-relevant options
        # (permissions, sandbox, working_dir, tools), not secrets. The
        # operator reading these holds the same token that set them and needs
        # to see the security posture, so only `env`, the usual carrier of
        # credentials, is redacted for backends that describe their options.
        Map.new(options, fn {key, value} ->
          {key, if(to_string(key) == "env", do: "[redacted]", else: value)}
        end)
    end
  end

  def redact_options(_spec, options), do: options

  defp maybe_terminate(mod, session) do
    if function_exported?(mod, :terminate_session, 1), do: mod.terminate_session(session)
  rescue
    _ -> :ok
  end

  defp existing_atom(k) when is_binary(k) do
    {:ok, String.to_existing_atom(k)}
  rescue
    ArgumentError -> :error
  end

  defp existing_atom(_), do: :error

  defp value(spec, k, v) when is_binary(v) do
    if k in spec.atom_values do
      case existing_atom(String.replace(v, "-", "_")) do
        {:ok, atom} -> atom
        :error -> v
      end
    else
      v
    end
  end

  defp value(_spec, _k, v), do: v
end
