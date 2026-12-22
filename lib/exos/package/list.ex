defmodule ExOS.Package.List do
  @moduledoc "List the pinned selections in one authorized profile."
  @behaviour ExOS.Capability
  alias ExOS.Package

  @impl true
  def descriptor do
    Package.descriptor(
      "list",
      "List installed packages as sorted name=version pairs and the active generation.",
      %{},
      results()
    )
  end

  @doc false
  def results do
    %{
      "generation" => Package.string(128),
      "packages" => %{"type" => "array", "maxItems" => 32, "items" => Package.string(193)}
    }
  end

  @impl true
  def execute(context, input) do
    with {:ok, snapshot} <- Package.snapshot(context, input), do: {:ok, result(snapshot)}
  end

  @doc false
  def result(snapshot) do
    pairs =
      for name <- Enum.sort(snapshot.installed),
          do: name <> "=" <> snapshot.packages[name]["version"]

    Map.merge(snapshot.source, %{"generation" => snapshot.generation, "packages" => pairs})
  end
end
