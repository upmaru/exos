defmodule ExOS.IncusAccess.Authority do
  @moduledoc """
  Whose access lists count on this machine: one gateway of the seed, with its public keys.

  The seed is read again for each list, so a changed key needs no restart. Only root can
  change the seed.
  """

  alias ExOS.Gateway.Seed

  @enforce_keys [:gateway, :host_id, :keys]
  defstruct @enforce_keys

  @type t :: %__MODULE__{gateway: String.t(), host_id: String.t(), keys: [Seed.Key.t(), ...]}

  @doc "Reads the seed. Without a key of `gateway` in it, nobody can sign a list."
  @spec load(Path.t(), String.t()) :: {:ok, t()} | {:error, :no_authority}
  def load(seed_file, gateway) do
    with {:ok, seed} <- Seed.load(seed_file),
         [_ | _] = keys <- for({{^gateway, _}, key} <- seed.keys, do: key) do
      {:ok, %__MODULE__{gateway: gateway, host_id: seed.host_id, keys: keys}}
    else
      _ -> {:error, :no_authority}
    end
  end

  @doc """
  The public keys that are valid at `now`.

  The time comes from this machine and not from the list, because the holder of an ended
  key could write any time into a list.
  """
  @spec keys_at(t(), integer()) :: [binary()]
  def keys_at(%__MODULE__{keys: keys}, now),
    do: for(key <- keys, Seed.Key.valid_at?(key, now), do: key.public_key)
end
