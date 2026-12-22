defmodule ExOS.Nonce do
  @moduledoc """
  The random value a gateway puts in every request body that carries content.

  The journal keeps the signed SHA-256 of the body in the clear. Without a value
  nobody can guess, a copy of the database would confirm a guess at the rest of
  the body, such as a password. The nonce itself is stored only inside sealed
  content.
  """

  @doc "Whether `value` can hold 128 random bits as unpadded base64url."
  @spec valid?(term()) :: boolean()
  def valid?(value), do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9_-]{22,128}\z/, value)
end
