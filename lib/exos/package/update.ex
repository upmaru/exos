defmodule ExOS.Package.Update do
  @moduledoc "Update all installed names together to one allowed bundle pin."
  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Package.Preview

  @impl true
  def descriptor do
    Package.mutation(
      "update",
      "Update all installed names together to one allowed bundle pin. Requires the package.preview digest and a single-use approval.",
      %{"pin" => Package.string(64)},
      Package.List.results()
    )
  end

  @impl true
  def execute(context, %{"pin" => selection} = input) do
    Preview.apply_change(context, input, "update", selection)
  end
end
