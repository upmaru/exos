defmodule ExOS.Package.Remove do
  @moduledoc "Remove an installed package by name."
  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Package.Preview

  @impl true
  def descriptor do
    Package.mutation(
      "remove",
      "Remove an installed package by name. Requires the package.preview digest and a single-use approval.",
      %{"name" => Package.string(64)},
      Package.List.results()
    )
  end

  @impl true
  def execute(context, %{"name" => selection} = input) do
    Preview.apply_change(context, input, "remove", selection)
  end
end
