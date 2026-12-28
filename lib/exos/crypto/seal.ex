defmodule ExOS.Crypto.Seal do
  @moduledoc """
  Seals bytes to an X-Wing recipient in the `exos-seal/1` envelope:

      exos-seal/1.<encapsulation>.<nonce>.<ciphertext and tag>

  Each part is unpadded base64url. Every envelope has its own encapsulation, so
  its own AES-256-GCM key: HKDF-SHA-256 of the shared secret, with no salt and
  the info `"exos-seal/1" <> <<0>> <> context`. The context is also the associated
  data, which stops an envelope being moved to another purpose or record.

  Core only seals. Opening belongs to whoever holds the recipient's private key.
  """

  alias ExOS.Crypto.XWing

  @version "exos-seal/1"
  @salt <<0::256>>

  @spec seal(binary(), String.t(), binary()) ::
          {:ok, String.t()} | {:error, :invalid_public_key}
  def seal(public_key, context, plaintext) when is_binary(context) and is_binary(plaintext) do
    with {:ok, secret, encapsulation} <- XWing.encapsulate(public_key) do
      nonce = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          derive(secret, context),
          nonce,
          plaintext,
          context,
          16,
          true
        )

      parts = Enum.map([encapsulation, nonce, ciphertext <> tag], &encode/1)
      {:ok, Enum.join([@version | parts], ".")}
    end
  end

  @doc "The length of the plaintext in an envelope that someone else sealed."
  @spec plaintext_length(term()) :: {:ok, non_neg_integer()} | :error
  def plaintext_length(envelope) when is_binary(envelope) do
    with [@version, encapsulation, nonce, sealed] <- String.split(envelope, "."),
         {:ok, <<_::binary-size(1120)>>} <- decode(encapsulation),
         {:ok, <<_::binary-size(12)>>} <- decode(nonce),
         {:ok, sealed} when byte_size(sealed) >= 16 <- decode(sealed) do
      {:ok, byte_size(sealed) - 16}
    else
      _ -> :error
    end
  end

  def plaintext_length(_), do: :error

  # HKDF-SHA-256 (RFC 5869). One expansion block is exactly the 32-byte key.
  defp derive(secret, context) do
    prk = :crypto.mac(:hmac, :sha256, @salt, secret)
    :crypto.mac(:hmac, :sha256, prk, [@version, 0, context, 1])
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
  defp decode(part), do: Base.url_decode64(part, padding: false)
end
