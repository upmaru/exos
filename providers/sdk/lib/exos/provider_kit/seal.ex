defmodule ExOS.ProviderKit.Seal do
  @moduledoc """
  Seals bodies to the reader key of the gateway, as `ExOS.Journal.Content` in core does.

  The envelope is `exos-seal/1`: X-Wing (ML-KEM-768 and X25519), HKDF-SHA-256 and
  AES-256-GCM. The context names the host and a new content ID, so an envelope opens only as
  the content that it was made for. The provider cannot open one, and there is deliberately
  no code for it here.
  """

  @version "exos-seal/1"
  @label <<0x5C, 0x2E, 0x2F, 0x2F, 0x5E, 0x5C>>
  @key_bytes 1_216

  @typedoc "What ExOS sends on `/provider/observe`."
  @type reader :: %{host_id: String.t(), key_id: String.t(), public_key: binary()}

  @doc "The reader in a message of ExOS, or `:error`."
  @spec reader(term()) :: {:ok, reader()} | :error
  def reader(%{"host_id" => host, "key_id" => id, "public_key" => key} = reader)
      when map_size(reader) == 3 and is_binary(host) and is_binary(id) and is_binary(key) do
    case Base.url_decode64(key, padding: false) do
      {:ok, <<key::binary-size(@key_bytes)>>} ->
        {:ok, %{host_id: host, key_id: id, public_key: key}}

      _ ->
        :error
    end
  end

  def reader(_), do: :error

  @doc "The `content` of a record. `:error` means that the key cannot be used."
  @spec content(reader(), binary()) :: {:ok, map()} | :error
  def content(%{host_id: host, key_id: key_id, public_key: key}, bytes) do
    id = uuid()

    with {:ok, sealed} <- seal(key, "journal/#{host}/#{id}", bytes),
         do: {:ok, %{"id" => id, "key_id" => key_id, "sealed" => sealed}}
  end

  defp seal(<<mlkem::binary-size(1_184), x25519::binary-size(32)>>, context, bytes) do
    {ss_m, ct_m} = :crypto.encapsulate_key(:mlkem768, mlkem)
    {ct_x, ephemeral} = :crypto.generate_key(:ecdh, :x25519)
    ss_x = :crypto.compute_key(:ecdh, x25519, ephemeral, :x25519)
    secret = :crypto.hash(:sha3_256, [ss_m, ss_x, ct_x, x25519, @label])
    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, secret)
    key = :crypto.mac(:hmac, :sha256, prk, [@version, 0, context, 1])
    nonce = :crypto.strong_rand_bytes(12)

    {sealed, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, bytes, context, 16, true)

    parts = for part <- [ct_m <> ct_x, nonce, sealed <> tag], do: encode(part)
    {:ok, Enum.join([@version | parts], ".")}
  rescue
    # Never surface the exception: its arguments can hold the body.
    ErlangError -> :error
  end

  # UUIDv7, as every ID in the journal.
  defp uuid do
    <<a::12, b::62, _::6>> = :crypto.strong_rand_bytes(10)
    bytes = <<System.system_time(:millisecond)::48, 7::4, a::12, 2::2, b::62>>

    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4), e::binary>> =
      Base.encode16(bytes, case: :lower)

    Enum.join([a, b, c, d, e], "-")
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
