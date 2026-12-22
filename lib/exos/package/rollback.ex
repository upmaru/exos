defmodule ExOS.Package.Rollback do
  @moduledoc "Restore a retained generation and its pin in this profile."
  @behaviour ExOS.Capability

  alias ExOS.Package
  alias ExOS.Package.Preview

  @impl true
  def descriptor do
    Package.mutation(
      "rollback",
      "Restore a retained generation and its pin in this profile. Requires the package.preview digest and a single-use approval.",
      %{"generation" => Package.string(64)},
      Package.List.results()
    )
  end

  @impl true
  def execute(context, %{"generation" => selection} = input) do
    Preview.apply_change(context, input, "rollback", selection)
  end
end
