defmodule ExOS.Capability.Schema do
  @moduledoc """
  Closed JSON Schema objects. Only results may include bounded arrays of strings or integers.
  Reject unsupported keywords at registration so none can be silently ignored.
  """

  @max_integer 9_007_199_254_740_991

  def valid?(schema, side \\ :input)

  def valid?(
        %{
          "type" => "object",
          "properties" => properties,
          "required" => required,
          "additionalProperties" => false
        } = schema,
        side
      )
      when map_size(schema) == 4 and map_size(properties) <= 32 and length(required) <= 32 do
    Enum.all?(properties, &property?(&1, side)) and Enum.uniq(required) == required and
      Enum.all?(required, &Map.has_key?(properties, &1))
  end

  def valid?(_, _), do: false

  defp property?({key, schema}, side) do
    is_binary(key) and byte_size(key) in 1..128 and String.valid?(key) and
      supported?(schema, side)
  end

  defp supported?(%{"type" => "array", "maxItems" => max, "items" => item} = schema, :result) do
    map_size(schema) == 3 and max in 1..32 and array_item?(item)
  end

  defp supported?(schema, _), do: scalar?(schema)

  defp array_item?(%{"type" => "string", "maxLength" => max} = item),
    do: max in 1..255 and scalar?(item)

  defp array_item?(%{"type" => "integer"} = item), do: scalar?(item)
  defp array_item?(_), do: false

  defp scalar?(%{"type" => "string", "maxLength" => max} = schema),
    do: map_size(schema) == 2 and max in 1..4096

  defp scalar?(%{"type" => type} = schema),
    do: map_size(schema) == 1 and type in ["boolean", "integer"]

  defp scalar?(_), do: false

  @doc "Checks a decoded JSON object against a previously validated schema."
  def accepts?(%{"properties" => properties, "required" => required}, object)
      when map_size(object) <= map_size(properties) and not is_struct(object) do
    Enum.all?(required, &Map.has_key?(object, &1)) and
      Enum.all?(object, fn {key, value} -> matches?(Map.get(properties, key), value) end)
  end

  def accepts?(_, _), do: false

  defp matches?(%{"type" => "array", "maxItems" => max, "items" => item}, values)
       when length(values) <= max, do: Enum.all?(values, &matches?(item, &1))

  defp matches?(%{"type" => "string", "maxLength" => max}, value) when is_binary(value),
    do:
      byte_size(value) <= 4 * max and String.valid?(value) and
        length(String.codepoints(value)) <= max

  defp matches?(%{"type" => "integer"}, value),
    do: is_integer(value) and abs(value) <= @max_integer

  defp matches?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp matches?(_, _), do: false
end
