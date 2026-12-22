defmodule ExOS.SealReader do
  @moduledoc """
  The recipient's side of `exos-seal/1`, for tests only. Core must not gain it.

  `test/fixtures/exos-seal-v1.json` was produced by Apple CryptoKit, which makes
  this reader answerable to an independent X-Wing implementation.
  """

  @doc "A reader key pair: the raw public key and the private parts."
  def keypair do
    {mlkem, mlkem_private} = :crypto.generate_key(:mlkem768, [])
    {x25519, x25519_private} = :crypto.generate_key(:ecdh, :x25519)
    {mlkem <> x25519, %{mlkem: mlkem_private, x25519: x25519_private, x25519_public: x25519}}
  end

  @doc "The seed's `reader` object for a public key."
  def document(public),
    do: %{"alg" => "X-Wing", "public_key" => Base.url_encode64(public, padding: false)}

  def open(private, context, envelope) do
    ["exos-seal/1", encapsulation, nonce, sealed] = split(envelope)
    <<ct_m::binary-size(1088), ct_x::binary-size(32)>> = decode(encapsulation)
    sealed = decode(sealed)
    size = byte_size(sealed) - 16
    <<ciphertext::binary-size(^size), tag::binary-size(16)>> = sealed

    secret =
      :crypto.hash(:sha3_256, [
        :crypto.decapsulate_key(:mlkem768, private.mlkem, ct_m),
        :crypto.compute_key(:ecdh, ct_x, private.x25519, :x25519),
        ct_x,
        private.x25519_public,
        "\\.//^\\"
      ])

    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, secret)
    key = :crypto.mac(:hmac, :sha256, prk, ["exos-seal/1", 0, context, 1])

    :crypto.crypto_one_time_aead(
      :aes_256_gcm,
      key,
      decode(nonce),
      ciphertext,
      context,
      tag,
      false
    )
  end

  # The version itself contains no dot.
  defp split(envelope), do: String.split(envelope, ".")
  defp decode(part), do: Base.url_decode64!(part, padding: false)
end
