defmodule ExOS.CryptoTest do
  use ExUnit.Case, async: true

  alias ExOS.Crypto

  @supports [kems: [:mlkem768], public_keys: [:mldsa65]]
  @info %{
    cryptolib_version_compiled: ~c"OpenSSL 3.5.0",
    cryptolib_version_linked: ~c"OpenSSL 3.5.0"
  }

  test "refuses either missing algorithm, including runtimes with no KEM category" do
    assert {:error, {:crypto_not_post_quantum, :mlkem768}} =
             Crypto.check([public_keys: [:mldsa65]], @info, ~c"16.3")

    assert {:error, {:crypto_not_post_quantum, :mldsa65}} =
             Crypto.check([kems: [:mlkem768], public_keys: [:eddsa]], @info, ~c"16.3")
  end

  test "checks both OpenSSL versions and the OTP 28.4 floor" do
    assert :ok = Crypto.check(@supports, @info, ~c"16.3")
    assert {:error, {:crypto_not_post_quantum, :otp}} = Crypto.check(@supports, @info, ~c"16.2.9")

    assert {:error, {:crypto_not_post_quantum, :openssl_compiled}} =
             Crypto.check(
               @supports,
               %{@info | cryptolib_version_compiled: ~c"OpenSSL 3.4.5"},
               ~c"16.3"
             )

    assert {:error, {:crypto_not_post_quantum, :openssl_linked}} =
             Crypto.check(
               @supports,
               %{@info | cryptolib_version_linked: ~c"OpenSSL 3.4.5"},
               ~c"16.3"
             )
  end

  test "native ML-KEM-768 encapsulates and decapsulates a shared secret" do
    assert :ok = Crypto.check()
    {public, private} = :crypto.generate_key(:mlkem768, [])
    {secret, ciphertext} = :crypto.encapsulate_key(:mlkem768, public)
    assert byte_size(secret) == 32
    assert ^secret = :crypto.decapsulate_key(:mlkem768, private, ciphertext)
  end

  test "Teals verifies native ML-DSA-65 signatures with empty context" do
    {public, private} = :crypto.generate_key(:mldsa65, [])
    message = "exos-assertion/1" <> <<0>> <> "{}"
    signature = :crypto.sign(:mldsa65, :none, message, private)
    assert :ok = Teals.MLDSA65.verify(public, message, signature)
  end
end
