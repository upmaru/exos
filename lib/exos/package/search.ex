defmodule ExOS.Package.Search do
  @moduledoc "Search the package names in an authorized profile's pinned index."
  @behaviour ExOS.Capability
  alias ExOS.Package

  @impl true
  def descriptor do
    Package.descriptor(
      "search",
      "Find package names by case-insensitive substring. An empty query lists the pinned catalog.",
      %{"query" => Package.string(64)},
      %{"names" => %{"type" => "array", "maxItems" => 32, "items" => Package.string(64)}}
    )
  end

  @impl true
  def execute(context, %{"query" => query} = input) do
    with {:ok, snapshot} <- Package.snapshot(context, input) do
      needle = String.downcase(query)

      names =
        snapshot.packages
        |> Map.keys()
        |> Enum.filter(&String.contains?(String.downcase(&1), needle))
        |> Enum.sort()

      {:ok, Map.put(snapshot.source, "names", names)}
    end
  end
end
