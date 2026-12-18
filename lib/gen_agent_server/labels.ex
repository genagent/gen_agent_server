defmodule GenAgentServer.Labels do
  @moduledoc """
  Labels on agents: a small map of plain string keys and values that the
  server stores with an agent's definition, returns in agent reads and can
  filter `list_agents/1` by. The server gives labels no meaning; what the
  keys and values say is up to the host.

  Limits: at most 32 labels. A key is 1 to 63 characters: letters, digits,
  `.`, `_`, `:`, `/` and `-`, starting with a letter or digit. A value is a
  string of at most 256 bytes of UTF-8 without control characters (it may be
  empty).
  """

  @max_labels 32
  @max_value_bytes 256
  @key_re ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/-]{0,62}\z/
  @controls ~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u

  @type t :: %{optional(String.t()) => String.t()}

  @doc "The most labels one agent may carry."
  def max_labels, do: @max_labels

  @doc "The longest value, in bytes."
  def max_value_bytes, do: @max_value_bytes

  @doc """
  Checks a complete label map. Returns `:ok` or
  `{:error, {:invalid_labels, reason}}`, where `reason` is `:not_an_object`,
  `:too_many`, `{:key, key}` or `{:value, key}`. Values are never echoed.
  """
  @spec validate(term()) :: :ok | {:error, {:invalid_labels, term()}}
  def validate(labels) when is_map(labels) do
    cond do
      map_size(labels) > @max_labels -> {:error, {:invalid_labels, :too_many}}
      true -> Enum.reduce_while(labels, :ok, &check_pair/2)
    end
  end

  def validate(_labels), do: {:error, {:invalid_labels, :not_an_object}}

  @doc """
  Applies an update to stored labels: keys in `changes` are set, and a key set
  to `nil` is removed. The result is validated as a whole, so removing an
  invalid key from stored labels repairs them.
  """
  @spec merge(term(), term()) :: {:ok, t()} | {:error, {:invalid_labels, term()}}
  def merge(stored, changes) when is_map(changes) do
    base = if is_map(stored), do: stored, else: %{}

    merged =
      Enum.reduce(changes, base, fn
        {k, nil}, acc -> Map.delete(acc, k)
        {k, v}, acc -> Map.put(acc, k, v)
      end)

    with :ok <- validate(merged), do: {:ok, merged}
  end

  def merge(_stored, _changes), do: {:error, {:invalid_labels, :not_an_object}}

  @doc "Whether `labels` is a valid label map."
  def valid?(labels), do: validate(labels) == :ok

  @doc "The labels of a stored definition, or an empty map when it has none or they are invalid."
  def of(%{"labels" => labels}) do
    if valid?(labels), do: labels, else: %{}
  end

  def of(_definition), do: %{}

  @doc """
  Whether `labels` carries every pair of `filter` with exactly that value.
  An empty filter matches everything.
  """
  def matches?(labels, filter) when is_map(filter),
    do: Enum.all?(filter, fn {k, v} -> Map.fetch(labels, k) == {:ok, v} end)

  defp check_pair({k, v}, :ok) do
    cond do
      not valid_key?(k) -> {:halt, {:error, {:invalid_labels, {:key, k}}}}
      not valid_value?(v) -> {:halt, {:error, {:invalid_labels, {:value, k}}}}
      true -> {:cont, :ok}
    end
  end

  defp valid_key?(k), do: is_binary(k) and Regex.match?(@key_re, k)

  defp valid_value?(v),
    do:
      is_binary(v) and byte_size(v) <= @max_value_bytes and String.valid?(v) and
        not Regex.match?(@controls, v)
end
