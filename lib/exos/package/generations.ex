defmodule ExOS.Package.Generations do
  @moduledoc "Discover retained selections and allowed update pins for one live profile."
  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Package.Profile

  @impl true
  def descriptor do
    ids = %{"type" => "array", "maxItems" => 32, "items" => Package.string(64)}

    Package.descriptor(
      "generations",
      "List pins and up to 32 retained generation IDs in lexical order. Start after an empty string, then use the last ID.",
      %{"after" => Package.string(64)},
      %{
        "generation" => Package.string(64),
        "pin" => Package.string(64),
        "generations" => ids,
        "pins" => ids
      }
    )
  end

  @impl true
  def execute(context, %{"after" => cursor} = input) do
    with {:ok, %{state: state} = snapshot} <- Package.snapshot(context, input),
         {:ok, ids} <- Profile.generations(state, cursor) do
      {:ok,
       Map.merge(snapshot.source, %{
         "generation" => snapshot.generation,
         "pin" => snapshot.pin,
         "generations" => ids,
         "pins" => Enum.sort(Map.keys(state.catalogs))
       })}
    else
      _ -> {:error, :unavailable}
    end
  end
end
