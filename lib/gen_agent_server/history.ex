defmodule GenAgentServer.History do
  @moduledoc false

  alias ClaudeWrapper.History, as: Claude
  alias CodexWrapper.History, as: Codex

  @compile {:no_warn_undefined, [Claude, Claude.Entry, Codex]}
  @providers %{"claude" => Claude, "codex" => Codex}
  @sample_bytes 65_536
  @codex_rollout ~r/^rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-(?<id>[^_]+)(?:_(?<rollout>.+))?\.jsonl$/

  def configure!(sources) when is_map(sources) do
    Map.new(sources, fn
      {provider, %{"root" => root, "projects" => [_ | _] = projects} = spec}
      when is_map_key(@providers, provider) and map_size(spec) == 2 ->
        {provider, %{root: absolute!(root), projects: MapSet.new(projects, &absolute!/1)}}

      _ ->
        raise ArgumentError,
              "each history source needs a provider, root and nonempty projects list"
    end)
  end

  def configure!(_), do: raise(ArgumentError, "history_sources must be an object")

  def list(sources, _opts) when map_size(sources) == 0, do: {:error, :history_disabled}

  def list(sources, opts) do
    with {:ok, provider} <- provider_filter(opts[:provider]),
         {:ok, project} <- project_filter(opts[:project]),
         {:ok, limit} <- limit(Keyword.get(opts, :limit, 30)),
         {:ok, entries} <- candidates(sources, provider, project) do
      rows =
        entries
        |> Enum.sort_by(&sort_key/1)
        |> Stream.flat_map(&row/1)
        |> Enum.take(limit)

      {:ok, rows}
    end
  end

  defp provider_filter(nil), do: {:ok, nil}
  defp provider_filter(provider) when is_map_key(@providers, provider), do: {:ok, provider}
  defp provider_filter(_), do: {:error, :invalid_history_provider}

  defp project_filter(nil), do: {:ok, nil}

  defp project_filter(path) do
    case absolute(path) do
      nil -> {:error, :invalid_history_project}
      path -> {:ok, path}
    end
  end

  defp limit(n) when is_integer(n) and n in 1..100, do: {:ok, n}
  defp limit(_), do: {:error, :invalid_history_limit}

  defp absolute!(path) do
    absolute(path) || raise ArgumentError, "history roots and projects must be absolute paths"
  end

  defp absolute(path) when is_binary(path) do
    if String.valid?(path) and not String.contains?(path, <<0>>) and Path.type(path) == :absolute,
      do: Path.expand(path)
  end

  defp absolute(_), do: nil

  defp candidates(sources, provider_filter, project) do
    selected =
      for {provider, source} <- sources,
          provider_filter in [nil, provider],
          is_nil(project) or MapSet.member?(source.projects, project) do
        {provider, source.root, if(project, do: MapSet.new([project]), else: source.projects)}
      end

    Enum.reduce_while(selected, {:ok, []}, fn {provider, root, projects}, {:ok, acc} ->
      case files(provider, root, projects) do
        {:ok, entries} -> {:cont, {:ok, entries ++ acc}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp files(provider, root, projects) do
    with true <- Code.ensure_loaded?(@providers[provider]),
         {:ok, files} <- native_files(provider, root) do
      entries =
        for {id, path, rollout, archived?} <- files,
            {:ok, path, stat} <- [regular_file(root, path)] do
          %{
            id: id,
            path: path,
            rollout: rollout,
            archived?: archived?,
            provider: provider,
            projects: projects,
            root: root,
            identity: identity(stat),
            mtime: stat.mtime
          }
        end

      {:ok, dedupe(provider, entries)}
    else
      _ -> {:error, {:history_unavailable, provider}}
    end
  end

  defp dedupe("codex", entries), do: Enum.uniq_by(entries, &{&1.id, &1.rollout, &1.archived?})
  defp dedupe("claude", entries), do: entries

  defp native_files("claude", root) do
    with {:ok, files} <- Claude.list_session_files(Claude.at(root)) do
      {:ok, for({id, path, _slug} <- files, do: {id, path, nil, false})}
    end
  end

  defp native_files("codex", root) do
    # Keep the configured root out of wildcard matching. The native reader
    # still interprets the rollout records after discovery.
    patterns = [
      {~c"sessions/*/*/*/rollout-*.jsonl", false},
      {~c"archived_sessions/rollout-*.jsonl", true}
    ]

    entries =
      for {pattern, archived?} <- patterns,
          match <- :filelib.wildcard(pattern, String.to_charlist(root)),
          relative = List.to_string(match),
          Enum.all?(Path.split(relative), &(not String.starts_with?(&1, "."))),
          path = Path.join(root, relative),
          %{"id" => id, "rollout" => rollout} <-
            [Regex.named_captures(@codex_rollout, Path.basename(path))] do
        {id, path, if(rollout == "", do: nil, else: rollout), archived?}
      end

    {:ok, entries}
  end

  defp regular_file(root, path) do
    with {:ok, relative} <- Path.safe_relative(Path.relative_to(path, root), root),
         path = Path.join(root, relative),
         {:ok, %File.Stat{type: :regular} = stat} <- File.lstat(path, time: :posix) do
      {:ok, path, stat}
    end
  end

  defp sort_key(entry),
    do: {-entry.mtime, entry.provider, entry.id, entry.rollout || "", entry.archived?, entry.path}

  defp row(entry) do
    with {:ok, path, current} <- regular_file(entry.root, entry.path),
         true <- identity(current) == entry.identity,
         {:ok, {:ok, bytes, complete?}} <-
           File.open(path, [:read, :raw, :binary], &read_sample(&1, entry)),
         project when is_binary(project) <- project_from_sample(entry.provider, bytes, complete?),
         true <- MapSet.member?(entry.projects, project),
         {:ok, modified} <- DateTime.from_unix(entry.mtime) do
      [
        %{
          "provider" => entry.provider,
          "session_id" => entry.id,
          "rollout_id" => entry.rollout,
          "project" => project,
          "archived" => entry.archived?,
          "modified_at" => DateTime.to_iso8601(modified)
        }
      ]
    else
      _ -> []
    end
  end

  defp read_sample(io, entry) do
    with {:ok, info} <- :file.read_file_info(io, time: :posix),
         %File.Stat{type: :regular} = stat <- File.Stat.from_record(info),
         true <- identity(stat) == entry.identity,
         {:ok, _, current} <- regular_file(entry.root, entry.path),
         true <- identity(current) == entry.identity do
      case :file.read(io, @sample_bytes + 1) do
        {:ok, <<sample::binary-size(@sample_bytes), _>>} -> {:ok, sample, false}
        {:ok, sample} -> {:ok, sample, true}
        other -> other
      end
    end
  end

  defp identity(stat), do: {stat.major_device, stat.minor_device, stat.inode}

  # A sample cut short must discard the trailing record fragment.
  defp project_from_sample(provider, bytes, complete?) do
    lines = :binary.split(bytes, "\n", [:global])
    lines = if complete?, do: lines, else: Enum.drop(lines, -1)
    Enum.find_value(lines, &record_project(provider, &1))
  end

  defp record_project("claude", line) do
    case Claude.parse_line(line) do
      {:ok, {:other, _, %{"type" => type}}} when not is_binary(type) -> nil
      {:ok, entry} -> absolute(Claude.Entry.cwd(entry))
      :error -> nil
    end
  rescue
    _ in [Protocol.UndefinedError, ArgumentError, UnicodeConversionError] -> nil
  end

  defp record_project("codex", line) do
    case Codex.parse_line(line) do
      {:ok, %{type: type, payload: %{"cwd" => cwd}}} when type in ["session_meta", nil] ->
        absolute(cwd)

      _ ->
        nil
    end
  end
end
