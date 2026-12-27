defmodule ExOS.Providers.Binding do
  @moduledoc """
  A provider that was verified for one target: the operator's entry, the packaged files
  and the running provider all agree.

  `guard` is the provider's replay guard. It is new at every start of the provider.
  """
  alias ExOS.Providers.Contract

  @enforce_keys [
    :provider,
    :version,
    :target,
    :generation,
    :socket,
    :cassette,
    :guard,
    :contracts
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          provider: String.t(),
          version: String.t(),
          target: String.t(),
          generation: String.t(),
          socket: Path.t(),
          cassette: %{name: String.t(), digest: String.t()},
          guard: String.t(),
          contracts: %{String.t() => Contract.t()}
        }
end
