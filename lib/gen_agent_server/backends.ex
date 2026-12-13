defmodule GenAgentServer.Backends do
  @moduledoc """
  Maps backend names used in personas (`"claude"`, `"codex"`, ...) to
  `GenAgent.Backend` modules, and converts JSON option values to the terms
  each backend expects.

  Built-ins are registered only when their package is installed. Add or
  replace backends with the `:backends` option:

      backends: %{"fake" => %{module: MyFakeBackend}}

  A backend that implements `c:GenAgent.Backend.options_schema/0` describes its
  own options: enum and atom values come from the schema, options marked
  `internal: true` are reserved (the runner and the backend manage them), and
  validation runs through `GenAgent.Backend.validate_options/2`.

  A backend without a schema can still be described by hand with
  `atom_values: [...]` (option names whose string values become atoms) and
  `reserved: [...]`. Its options are then validated by its `start_session/1`,
  which for the CLI backends checks options without spawning anything.
  """

  @builtin %{
    # `hooks: :claude`: the server can wire provider hooks (`hooks: true`)
    # through this backend's `settings` and `env` options.
    # `admin_only`: options that shape the launch, never set with runner access.
    # `live_option`: `deliver/3` works only with this option value.
    "claude" => %{
      module: GenAgent.Backends.Claude,
      hooks: :claude,
      admin_only: ["mode"],
      live_option: {:mode, :duplex}
    },
    "codex" => %{module: GenAgent.Backends.Codex}
  }

  @tag_key :gen_agent_server_tag_errors

  @type spec :: %{module: module(), atom_values: [String.t()], reserved: [String.t()]}

  @doc """
  Whether an agent launched with `opts` can take `GenAgent.deliver/3`: the
  backend implements it and, where the spec names a `:live_option`, `opts`
  has that value.
  """
  def live?(spec, opts) do
    GenAgent.Backend.supports?(spec.module, :deliver) and
      case spec[:live_option] do
        nil -> true
        {key, value} -> opts[key] == value
      end
  end

  @doc "Built-in backends whose modules are available, merged with `extra`."
  @spec registry(map()) :: %{String.t() => spec()}
  def registry(extra \\ %{}) do
    @builtin
    |> Map.filter(fn {_name, %{module: mod}} -> Code.ensure_loaded?(mod) end)
    |> Map.new(fn {name, spec} -> {name, normalize(spec)} end)
    |> Map.merge(Map.new(extra, fn {name, spec} -> {name, normalize(spec)} end))
  end

  defp normalize(mod) when is_atom(mod), do: %{module: mod, atom_values: [], reserved: []}
  defp normalize(%{module: _} = spec), do: Map.merge(%{atom_values: [], reserved: []}, spec)

  # The server's own credentials: agents must not inherit them.
  @scrubbed_env [
    "GEN_AGENT_SERVER_TOKEN",
    "GEN_AGENT_SERVER_TOKEN_FILE",
    "GEN_AGENT_SERVER_RUNNER_TOKEN",
    "GEN_AGENT_SERVER_RUNNER_TOKEN_FILE"
  ]

  @doc "Variables always removed from agent CLI environments."
  def scrubbed_env, do: @scrubbed_env

  @doc """
  Unsets the server's credential variables (plus `extra` names) in the `:env`
  of backend options, for backends whose schema has an `:env` option. The
  adapters unset an inherited variable whose value is `false`. Explicit `:env`
  entries (a map or `{name, value}` list) win. The server's own environment is
  not changed.
  """
  @spec scrub_env(spec(), keyword(), [String.t()]) :: keyword()
  def scrub_env(spec, opts, extra \\ []) do
    if scrubs_env?(spec) do
      scrub = Map.new(@scrubbed_env ++ extra, &{&1, false})
      explicit = Map.new(opts[:env] || [], fn {k, v} -> {env_name(k), v} end)
      Keyword.put(opts, :env, Map.merge(scrub, explicit))
    else
      opts
    end
  end

  # Names are compared as strings where that is possible (strings, atoms,
  # charlists); any other term is kept as is for the backend to reject.
  defp env_name(k) when is_binary(k), do: k
  defp env_name(k) when is_atom(k), do: Atom.to_string(k)

  defp env_name(k) when is_list(k) do
    List.to_string(k)
  rescue
    _ -> k
  end

  defp env_name(k), do: k

  @doc "The backend's option schema (`GenAgent.Backend.options_schema/1`), or nil."
  @spec schema(spec()) :: GenAgent.Backend.options_schema() | nil
  def schema(spec), do: GenAgent.Backend.options_schema(spec.module)

  @doc """
  Router-managed keys, the schema's `internal: true` options, and any
  hand-listed reserved keys.
  """
  def reserved(spec), do: Enum.uniq(["backend" | spec.reserved ++ internal_keys(spec)])

  @doc "Option names (strings) the backend's schema marks `internal: true`."
  def internal_keys(spec),
    do: for({key, %{internal: true}} <- schema(spec) || [], do: Atom.to_string(key))

  @doc """
  Whether a backend error means the session to resume no longer exists: core's
  normalized `%GenAgent.Backend.Error{kind: :session_not_found}` (the id is in
  `raw.session_id`). This is the only form that clears a stored id after a
  failed turn, because it is the only one core resets the backend session for.
  """
  @spec resume_target_missing?(term()) :: boolean()
  def resume_target_missing?(%GenAgent.Backend.Error{kind: :session_not_found}), do: true
  def resume_target_missing?(_reason), do: false

  @doc """
  The same check for a resume that fails at startup, where the legacy
  `{:session_not_found, id}` of older adapters is also honoured, but only for
  the id that was being resumed.
  """
  @spec resume_target_missing?(term(), String.t()) :: boolean()
  def resume_target_missing?({:session_not_found, id}, attempted)
      when is_binary(id) and id != "" and id == attempted,
      do: true

  def resume_target_missing?(reason, _attempted), do: resume_target_missing?(reason)

  @doc "The nonempty missing session id of a normalized error, else nil."
  @spec missing_session_id(term()) :: String.t() | nil
  def missing_session_id(%GenAgent.Backend.Error{kind: :session_not_found, raw: raw}),
    do: raw_session_id(raw)

  def missing_session_id(_reason), do: nil

  # Pattern matching only: no payload shape (a struct without Access, say) can
  # raise here, and anything without a nonempty binary id is ignored.
  defp raw_session_id(%{session_id: id}) when is_binary(id) and id != "", do: id

  defp raw_session_id(%{__struct__: _}), do: nil

  defp raw_session_id(%{} = raw) do
    case Map.get(raw, "session_id") do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp raw_session_id(_raw), do: nil

  @doc """
  Convert string-keyed JSON options into a backend keyword list. Keys must be
  atoms the backend already knows (no atom creation from client input).
  """
  @spec to_opts(spec(), map()) :: {:ok, keyword()} | {:error, term()}
  def to_opts(spec, map) when is_map(map) do
    # Option atoms exist only once the backend (and what it references) is loaded.
    Code.ensure_loaded(spec.module)
    reserved = reserved(spec)
    schema = schema(spec) || []

    Enum.reduce_while(map, {:ok, []}, fn {k, v}, {:ok, acc} ->
      cond do
        k in reserved ->
          {:halt, {:error, {:reserved_option, k}}}

        true ->
          case existing_atom(k) do
            {:ok, key} -> {:cont, {:ok, [{key, value(spec, schema[key], k, v)} | acc]}}
            :error -> {:halt, {:error, {:unknown_option, k}}}
          end
      end
    end)
  end

  @doc """
  Convert and validate options. Uses `GenAgent.Backend.validate_options/2`
  (the backend's `check_options/1`, else its schema). A backend with neither
  is checked by opening and closing a session with `start_session/1`, and so
  is one that has only a schema, since a schema cannot express every rule.
  """
  @spec validate(spec(), map()) :: {:ok, keyword()} | {:error, term()}
  def validate(spec, map, scrub \\ []) do
    # Scrub first: the probe below calls the backend's start_session/1, which
    # can spawn its CLI.
    tag? = Process.get(@tag_key) == true

    with {:ok, opts} <- tagged(to_opts(spec, map), tag?, :server_error),
         :ok <- tagged(check_env_shape(opts), tag?, :server_error),
         opts = scrub_env(spec, opts, scrub),
         :ok <- tagged(check(spec.module, opts), tag?, :backend_error),
         do: {:ok, opts}
  end

  @doc """
  Runs `fun` (in the calling process) with validation errors tagged by origin,
  for callers that must not leak backend text: errors the server created from
  the request or schema become `{:server_error, reason}`, anything returned by
  a backend (`validate_options/2`, `start_session/1`) becomes
  `{:backend_error, reason}`. Without it errors keep their plain shapes.
  """
  def with_tagged_errors(fun) do
    Process.put(@tag_key, true)

    try do
      fun.()
    after
      Process.delete(@tag_key)
    end
  end

  @doc false
  def tagging?, do: Process.get(@tag_key) == true

  defp tagged({:error, reason}, true, label), do: {:error, {label, reason}}
  defp tagged(result, _tag?, _label), do: result

  # `env` is a map, or a list of {name, value} pairs, of string/atom names and
  # string or `false` values (what the adapters accept). Checked before the
  # scrub merge so a malformed container is an ordinary option error, with no
  # value in it.
  defp check_env_shape(opts) do
    case Keyword.fetch(opts, :env) do
      :error ->
        :ok

      {:ok, env} ->
        entries =
          cond do
            is_map(env) and not is_struct(env) -> {:ok, Map.to_list(env)}
            is_list(env) and not List.improper?(env) -> {:ok, env}
            true -> :error
          end

        # Only the container is checked here (a map, or a list of 2-tuples).
        # Names and values are the backend's to validate, so inputs it accepts
        # (charlists, for Codex) are not rejected.
        with {:ok, list} <- entries,
             true <- Enum.all?(list, &match?({_, _}, &1)) do
          :ok
        else
          _ -> {:error, {:invalid_option, :env, :invalid}}
        end
    end
  end

  @doc """
  True when the backend can honor the scrub: its schema has an `env` option
  where `false` means unset. Backends without one (for example HTTP backends)
  inherit the server environment.
  """
  def scrubs_env?(spec), do: Keyword.has_key?(schema(spec) || [], :env)

  defp check(mod, opts) do
    case GenAgent.Backend.validate_options(mod, opts) do
      :ok ->
        if function_exported?(mod, :check_options, 1), do: :ok, else: probe(mod, opts)

      :unknown ->
        probe(mod, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp probe(mod, opts) do
    case mod.start_session(opts) do
      {:ok, session} ->
        _ = maybe_terminate(mod, session)
        :ok

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:invalid_options, other}}
    end
  end

  @doc false
  def redact_options(spec, options, role \\ :admin)

  # A runner sees only the values of options the backend describes and marks
  # neither sensitive, internal nor secret. `env` is always hidden. Everything
  # is hidden for an unknown or schemaless backend and for keys the schema
  # lacks.
  #
  # `spec` may be a list of backends (the one an agent runs and the one its
  # persona resolves to now): a key is hidden when any of their schemas marks
  # it hidden for the role, and when none describes it.
  def redact_options(spec, options, role) when is_map(options) do
    schemas =
      for sp <- List.wrap(spec),
          sp != nil,
          schema = GenAgent.Backend.options_schema(sp.module),
          do: Map.new(schema, fn {k, m} -> {Atom.to_string(k), m} end)

    Map.new(options, fn {key, value} ->
      name = to_string(key)
      metas = for schema <- schemas, meta = schema[name], do: meta

      # gen_agent's `sensitive` flag marks security-relevant options
      # (permissions, sandbox, working_dir, tools), which operators need to
      # see: admins lose only `env` and `secret: true` options. Runners also
      # lose `sensitive` and `internal` ones. A key no schema describes is
      # hidden like a secret. Persistence keeps the real values;
      # restore_redacted/2 puts them back on write.
      flags = if role == :runner, do: [:sensitive, :internal, :secret], else: [:secret]

      hide? =
        name == "env" or metas == [] or
          Enum.any?(metas, fn meta -> Enum.any?(flags, &(is_map(meta) and meta[&1] == true)) end)

      {key, if(hide?, do: "[redacted]", else: value)}
    end)
  end

  def redact_options(_spec, options, _role), do: options

  # Never settable with runner access, whatever the backend's schema says:
  # `env` can carry credentials, and the manager takes `watchdog_ms` (the
  # server's own per-turn deadline) and `hooks` (provider hook wiring) before
  # the backend sees the options.
  @never_runner_settable ~w(env watchdog_ms hooks)

  @doc """
  Checks the raw override keys of a runner client against the backend: each
  must exist in the schema and be neither sensitive, internal nor secret;
  `env`, `watchdog_ms`, `hooks` and the spec's `:admin_only` keys are always
  refused.Without a schema every override
  is refused. Values are never part of the error.
  """
  def check_runner_overrides(_spec, overrides) when overrides == %{}, do: :ok

  def check_runner_overrides(spec, overrides) when is_map(overrides) do
    keys = overrides |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

    case schema(spec) do
      nil ->
        {:error, {:runner_options_without_schema, keys}}

      schema ->
        allowed =
          for {k, m} <- schema,
              not (m[:sensitive] == true or m[:internal] == true or m[:secret] == true),
              do: Atom.to_string(k)

        never = @never_runner_settable ++ Map.get(spec, :admin_only, [])

        case Enum.reject(keys, &(&1 in allowed and &1 not in never)) do
          [] -> :ok
          bad -> {:error, {:runner_forbidden_options, bad}}
        end
    end
  end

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

  # Strings become atoms where the schema says the option takes an atom, or
  # where a hand-written spec lists the option in `atom_values`.
  defp value(spec, option, k, v) when is_binary(v) do
    cond do
      atom_option?(option) and is_list(option[:values]) -> to_atom(option.values, v)
      option && option.type == :atom -> to_atom(nil, v)
      k in spec.atom_values -> to_atom(nil, v)
      true -> v
    end
  end

  defp value(_spec, _option, _k, v), do: v

  defp atom_option?(%{type: type}), do: type == :atom or (is_list(type) and :atom in type)
  defp atom_option?(_), do: false

  # With a value list, match by name (dashes allowed); no atoms are created.
  defp to_atom(values, v) when is_list(values) do
    wanted = String.replace(v, "-", "_")
    Enum.find(values, v, &(Atom.to_string(&1) == wanted))
  end

  defp to_atom(nil, v) do
    case existing_atom(String.replace(v, "-", "_")) do
      {:ok, atom} -> atom
      :error -> v
    end
  end
end
