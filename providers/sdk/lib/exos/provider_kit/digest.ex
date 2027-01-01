defmodule ExOS.ProviderKit.Digest do
  @moduledoc "A SHA-256 over JSON data whose value does not depend on key order."

  @spec of(term()) :: String.t()
  def of(value) do
    hash = :crypto.hash(:sha256, encode(value))
    "sha256:" <> Base.encode16(hash, case: :lower)
  end

  defp encode(map) when is_map(map) do
    members = for {key, value} <- Enum.sort(map), do: [Jason.encode!(key), ?:, encode(value)]
    [?{, Enum.intersperse(members, ?,), ?}]
  end

  defp encode(list) when is_list(list),
    do: [?[, list |> Enum.map(&encode/1) |> Enum.intersperse(?,), ?]]

  defp encode(scalar), do: Jason.encode!(scalar)
end
