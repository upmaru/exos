defmodule ExOS.Web.RequestJSON do
  @moduledoc "Reject ambiguous JSON object names before the controller interprets signed bytes."

  def decode!(bytes) do
    bytes |> Jason.decode!(objects: :ordered_objects) |> normalize(0)
  end

  defp normalize(_, depth) when depth > 64, do: raise(ArgumentError, "JSON too deep")

  defp normalize(%Jason.OrderedObject{values: entries}, depth) do
    Enum.reduce(entries, %{}, fn {key, value}, acc ->
      if Map.has_key?(acc, key), do: raise(ArgumentError, "duplicate JSON key")
      Map.put(acc, key, normalize(value, depth + 1))
    end)
  end

  defp normalize(items, depth) when is_list(items), do: Enum.map(items, &normalize(&1, depth + 1))
  defp normalize(value, _), do: value
end
