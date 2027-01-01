defmodule ExOS.ProviderKit do
  @moduledoc "Constants and formats of the provider protocol, version 1."

  @protocol "exos-provider/1"

  @doc "The protocol version this package speaks."
  def protocol, do: @protocol

  @doc "Whether a value may name a request, execution, step, target or binding."
  def identifier?(value),
    do: is_binary(value) and Regex.match?(~r/\A[A-Za-z0-9._:-]{1,128}\z/, value)

  @doc "Whether a value has the form of a plan digest."
  def digest?(value), do: is_binary(value) and Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, value)
end
