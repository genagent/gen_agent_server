defmodule GenAgentServer.PublicError do
  @moduledoc false

  def info(%GenAgent.Backend.Error{} = error) do
    %{
      "provider" => label(error.provider),
      "kind" => label(error.kind),
      "retryable" => error.retryable? == true,
      "status" => if(is_integer(error.status), do: error.status)
    }
  end

  def info(_reason), do: nil

  def describe(%GenAgent.Backend.Error{} = error) do
    case message(error.message) do
      text when text not in [nil, ""] -> text
      _ -> message("#{label(error.provider)}: #{label(error.kind)}")
    end
  end

  def describe(reason) when is_atom(reason) or is_binary(reason), do: label(reason)

  def describe({:interrupt, {kind, reason}}) when is_atom(kind) and is_atom(reason),
    do: message("interrupt: #{kind}: #{reason}")

  def describe({kind, reason}) when is_atom(kind) and is_atom(reason),
    do: message("#{kind}: #{reason}")

  def describe({kind, _}) when is_atom(kind), do: label(kind)
  def describe({kind, _, _}) when is_atom(kind), do: label(kind)
  def describe(%{__struct__: module}) when is_atom(module), do: label(module)
  def describe(_reason), do: "operation failed"

  def label(value) when is_atom(value) or is_binary(value), do: message(to_string(value))
  def label(_value), do: "unknown"

  defp message(value) when is_binary(value),
    do: value |> binary_part(0, min(byte_size(value), 256)) |> String.replace_invalid("")

  defp message(_value), do: nil
end
