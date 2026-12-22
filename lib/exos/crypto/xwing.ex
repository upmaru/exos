defmodule ExOS.Crypto.XWing do
  @moduledoc """
  X-Wing encapsulation (draft-connolly-cfrg-xwing-kem): ML-KEM-768 and X25519
  combined with SHA3-256. The secret holds while either component does.

  This composes OTP's `:crypto` only until Teals exposes a standalone KEM
  (upmaru/teals#45), and should then be replaced by it. Core has no use for
  decapsulation, so there is deliberately no way to open a seal here.
  """

  @mlkem_public 1184
  @label <<0x5C, 0x2E, 0x2F, 0x2F, 0x5E, 0x5C>>

  @type public_key :: <<_::9_728>>

  @doc """
  Returns a fresh 32-byte shared secret and its 1,120-byte ciphertext.

  Refuses a key of the wrong size, an ML-KEM key that fails the FIPS 203
  modulus check and an X25519 key of low order.
  """
  @spec encapsulate(binary()) ::
          {:ok, <<_::256>>, <<_::8_960>>} | {:error, :invalid_public_key}
  def encapsulate(<<mlkem::binary-size(@mlkem_public), x25519::binary-size(32)>>) do
    {ss_m, ct_m} = :crypto.encapsulate_key(:mlkem768, mlkem)
    {ct_x, ephemeral} = :crypto.generate_key(:ecdh, :x25519)
    ss_x = :crypto.compute_key(:ecdh, x25519, ephemeral, :x25519)

    {:ok, :crypto.hash(:sha3_256, [ss_m, ss_x, ct_x, x25519, @label]), ct_m <> ct_x}
  rescue
    # Never surface the exception: its arguments can hold key material.
    ErlangError -> {:error, :invalid_public_key}
  end

  def encapsulate(_), do: {:error, :invalid_public_key}
end
