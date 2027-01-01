defmodule ExOS.ProviderKit.Context do
  @moduledoc """
  What a handler knows about the request it serves.

  `restricted` lists the restricted settings that ExOS admitted, as
  `{:config, key}` or `{:device, name}`. A handler must refuse any other. It is empty
  while a plan is prepared and for a read. `options` is the provider's own term from
  its start.
  """
  @enforce_keys [:request_id, :deadline, :target, :generation]
  defstruct [
    :request_id,
    :deadline,
    :target,
    :generation,
    :execution_id,
    :step_id,
    :policy,
    :options,
    restricted: []
  ]

  @type t :: %__MODULE__{}
end
