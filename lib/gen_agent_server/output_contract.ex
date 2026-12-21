defmodule GenAgentServer.OutputContract do
  @moduledoc false

  @sources ~w(final_message structured_output)
  @scalar_types ~w(string integer number boolean null)
  @schema_bytes 16_384
  @output_bytes 65_536
  @max_depth 24

  def parse(nil), do: {:ok, nil}

  def parse(%{"source" => source, "schema" => %{"type" => "object"} = schema} = contract)
      when source in @sources and map_size(contract) == 2 do
    with {:ok, _} <- json_budget(schema, @schema_bytes, @max_depth),
         {:ok, shape} <- compile(schema) do
      {:ok, {source, shape}}
    else
      _ -> {:error, :invalid_output_contract}
    end
  end

  def parse(_), do: {:error, :invalid_output_contract}

  def put_result(result, nil, _response), do: result

  def put_result(result, {source, shape}, response) do
    with {:ok, value} <- extract(source, response),
         {:ok, _} <- json_budget(value, @output_bytes, @max_depth),
         true <- matches?(value, shape) do
      Map.put(result, "structured", value)
    else
      false -> Map.put(result, "structured_error", "schema_mismatch")
      {:error, reason} -> Map.put(result, "structured_error", Atom.to_string(reason))
    end
  end

  defp extract("structured_output", %{terminal: %{data: %{raw: %{"structured_output" => v}}}})
       when not is_nil(v),
       do: {:ok, v}

  defp extract("final_message", %{final_message: text}) when is_binary(text) and text != "" do
    if byte_size(text) > @output_bytes do
      {:error, :too_large}
    else
      case JSON.decode(text) do
        {:ok, nil} -> {:error, :missing}
        {:ok, value} -> {:ok, value}
        {:error, _} -> {:error, :malformed}
      end
    end
  end

  defp extract(_, _), do: {:error, :missing}

  defp compile(%{"type" => "object"} = schema) do
    properties = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])
    additional? = Map.get(schema, "additionalProperties", true)

    with true <-
           map_size(Map.drop(schema, ~w(type properties required additionalProperties))) == 0,
         true <- is_map(properties) and is_list(required) and is_boolean(additional?),
         true <- Enum.all?(required, &is_map_key(properties, &1)),
         {:ok, fields} <- compile_properties(properties) do
      {:ok, {:object, fields, required, additional?}}
    end
  end

  defp compile(%{"type" => "array", "items" => items} = schema) when map_size(schema) == 2 do
    with {:ok, item} <- compile(items), do: {:ok, {:array, item}}
  end

  defp compile(%{"type" => type} = schema) when type in @scalar_types and map_size(schema) == 1,
    do: {:ok, type}

  defp compile(_), do: :error

  defp compile_properties(properties) do
    Enum.reduce_while(properties, {:ok, %{}}, fn {key, schema}, {:ok, fields} ->
      case compile(schema) do
        {:ok, shape} -> {:cont, {:ok, Map.put(fields, key, shape)}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp matches?(value, {:object, fields, required, additional?}) when is_map(value) do
    Enum.all?(required, &is_map_key(value, &1)) and
      Enum.all?(value, fn {key, field} ->
        case Map.fetch(fields, key) do
          {:ok, shape} -> matches?(field, shape)
          :error -> additional?
        end
      end)
  end

  defp matches?(value, {:array, item}) when is_list(value),
    do: Enum.all?(value, &matches?(&1, item))

  defp matches?(value, "string"), do: is_binary(value)
  defp matches?(value, "integer") when is_float(value), do: trunc(value) == value
  defp matches?(value, "integer"), do: is_integer(value)
  defp matches?(value, "number"), do: is_number(value)
  defp matches?(value, "boolean"), do: is_boolean(value)
  defp matches?(value, "null"), do: is_nil(value)
  defp matches?(_, _), do: false

  # Spend the compact JSON byte budget as we traverse decoded provider data.
  # Stop before encoding a large string or descending into a deep container.
  defp json_budget(_value, remaining, depth) when remaining < 0 or depth < 0,
    do: {:error, :too_large}

  defp json_budget(value, remaining, depth) when is_map(value) and not is_struct(value) do
    spend_entries(value, remaining, fn
      {key, item}, room when is_binary(key) ->
        with {:ok, room} <- json_budget(key, room - 1, depth),
             do: json_budget(item, room, depth - 1)

      _, _ ->
        {:error, :malformed}
    end)
  end

  defp json_budget(value, remaining, depth) when is_list(value),
    do: spend_list(value, remaining - 2, depth - 1, 0)

  defp json_budget(value, remaining, _) when is_binary(value) do
    cond do
      byte_size(value) + 2 > remaining -> {:error, :too_large}
      String.valid?(value) -> spend_scalar(value, remaining)
      true -> {:error, :malformed}
    end
  end

  defp json_budget(value, remaining, _) when is_integer(value) do
    # The external term size bounds the digits the encoder may need to allocate.
    if :erlang.external_size(value) <= remaining + 8,
      do: spend_scalar(value, remaining),
      else: {:error, :too_large}
  end

  defp json_budget(value, remaining, _)
       when is_float(value) or is_boolean(value) or is_nil(value),
       do: spend_scalar(value, remaining)

  defp json_budget(_, _, _), do: {:error, :malformed}

  defp spend_entries(items, remaining, visit) do
    with {:ok, remaining} <- spend(2, remaining) do
      Enum.reduce_while(items, {:ok, remaining}, fn item, {:ok, room} ->
        separator = if room == remaining, do: 0, else: 1

        case visit.(item, room - separator) do
          {:ok, _} = ok -> {:cont, ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp spend_list([], remaining, _, _), do: spend(0, remaining)

  defp spend_list([head | tail], remaining, depth, separator) do
    with {:ok, room} <- json_budget(head, remaining - separator, depth),
         do: spend_list(tail, room, depth, 1)
  end

  defp spend_list(_, _, _, _), do: {:error, :malformed}

  defp spend_scalar(value, remaining),
    do: spend(IO.iodata_length(JSON.encode_to_iodata!(value)), remaining)

  defp spend(bytes, remaining) when bytes <= remaining, do: {:ok, remaining - bytes}
  defp spend(_, _), do: {:error, :too_large}
end
