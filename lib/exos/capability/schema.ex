defmodule ExOS.Capability.Schema do
  @moduledoc """
  Closed, flat JSON Schema objects for the first read-only capabilities.
  Reject unsupported keywords at registration so none can be silently ignored.
  """

  @max_integer 9_007_199_254_740_991

  def valid?(
        %{
          "type" => "object",
          "properties" => properties,
          "required" => required,
          "additionalProperties" => false
        } = schema
      )
      when map_size(schema) == 4 and map_size(properties) <= 32 and length(required) <= 32 do
    Enum.all?(properties, &property?/1) and Enum.uniq(required) == required and
      Enum.all?(required, &Map.has_key?(properties, &1))
  end

  def valid?(_), do: false

  defp property?({key, schema}) do
    is_binary(key) and byte_size(key) in 1..128 and String.valid?(key) and scalar?(schema)
  end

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

  defp matches?(%{"type" => "string", "maxLength" => max}, value) when is_binary(value),
    do:
      byte_size(value) <= 4 * max and String.valid?(value) and
        length(String.codepoints(value)) <= max

  defp matches?(%{"type" => "integer"}, value),
    do: is_integer(value) and abs(value) <= @max_integer

  defp matches?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp matches?(_, _), do: false
end
