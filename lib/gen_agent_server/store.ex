defmodule GenAgentServer.Store do
  @moduledoc """
  Persistence for personas and agents (including each agent's backend session
  id, so conversations resume after a restart). Job retention is configured separately via `GenAgentServer.JobStore`.

  The state is a JSON-compatible map `%{"personas" => %{}, "agents" => %{}}`.
  Implement this behaviour to back it with something other than a file.
  """

  @type state :: %{optional(String.t()) => map()}

  @callback init(keyword()) :: {:ok, term()} | {:error, term()}
  @callback load(term()) :: {:ok, state()} | {:error, term()}
  @callback save(term(), state()) :: :ok | {:error, term()}
end

defmodule GenAgentServer.Store.Memory do
  @moduledoc "No persistence: state lives only as long as the process."
  @behaviour GenAgentServer.Store
  @impl true
  def init(_opts), do: {:ok, nil}
  @impl true
  def load(_), do: {:ok, %{}}
  @impl true
  def save(_, _state), do: :ok
end

defmodule GenAgentServer.Store.File do
  @moduledoc "JSON file store. Writes atomically (temp file + rename) with mode 0600."
  @behaviour GenAgentServer.Store

  @impl true
  def init(opts), do: {:ok, Path.expand(Keyword.fetch!(opts, :path))}

  @impl true
  def load(path) do
    case File.read(path) do
      {:ok, bin} -> {:ok, JSON.decode!(bin)}
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, {:store_read_failed, path, reason}}
    end
  end

  @impl true
  def save(path, state) do
    tmp =
      path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".tmp"

    with {:ok, json} <- encode(state),
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- File.write(tmp, json),
             do: File.rename(tmp, path)
      after
        File.rm(tmp)
      end
    end
  end

  defp encode(state) do
    {:ok, JSON.encode!(state)}
  rescue
    _ -> {:error, :invalid_store_state}
  end
end
