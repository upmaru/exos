defmodule ExOS.Package.Metadata do
  @moduledoc "Inspect an exact name and revision returned by package.search."
  @behaviour ExOS.Capability
  alias ExOS.Package

  @impl true
  def descriptor do
    Package.descriptor(
      "metadata",
      "Inspect an exact package name at the revision returned by package.search.",
      Package.selection(),
      %{
        "name" => Package.string(64),
        "version" => Package.string(128),
        "description" => Package.string(1024)
      }
    )
  end

  @impl true
  def execute(context, input) do
    with {:ok, _snapshot, selection, description} <- Package.resolve(context, input) do
      {:ok, Map.put(selection, "description", description)}
    end
  end
end
