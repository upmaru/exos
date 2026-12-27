defmodule ExOS.Incus.Contracts do
  @moduledoc """
  The operations that this provider has, as one Tama operations document.

  The schemas and texts are those of `opsmaru_incus`. Only the operations listed here
  are taken from it. A change of a schema needs a new contract version.
  """
  alias Opsmaru.Incus.Operations.Composite

  @versions %{"incus_instance_create" => "1"}

  @doc "The document from which the cassette, the manifest and the checks are made."
  @spec document() :: map()
  def document do
    all = Composite.openapi()

    paths =
      for {operation, version} <- @versions, into: %{} do
        path = "/operations/" <> operation
        {path, put_in(all["paths"][path], ["post", "x-exos-contract-version"], version)}
      end

    %{all | "paths" => paths}
  end
end
