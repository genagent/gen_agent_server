defmodule GenAgentServer.PublicError do
  @moduledoc false

  def serialize(%GenAgent.Backend.Error{} = error) do
    %{
      "provider" => label(error.provider),
      "kind" => label(error.kind),
      "retryable?" => error.retryable? == true,
      "status" => if(is_integer(error.status), do: error.status),
      "message" => message(error.message)
    }
  end

  def serialize(reason) when is_atom(reason), do: label(reason)
  def serialize({kind, _}) when is_atom(kind), do: label(kind)
  def serialize({kind, _, _}) when is_atom(kind), do: label(kind)
  def serialize(%{__struct__: module}) when is_atom(module), do: label(module)
  def serialize(_reason), do: "operation failed"

  def describe(reason) do
    case serialize(reason) do
      description when is_binary(description) -> description
      fields -> JSON.encode!(fields)
    end
  end

  def label(value) when is_atom(value) or is_binary(value), do: message(to_string(value))
  def label(_value), do: "unknown"

  defp message(value) when is_binary(value),
    do: value |> binary_part(0, min(byte_size(value), 256)) |> String.replace_invalid("")

  defp message(_value), do: nil
end
