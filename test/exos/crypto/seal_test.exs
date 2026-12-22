defmodule ExOS.Crypto.SealTest do
  use ExUnit.Case, async: true

  alias ExOS.Crypto.{Seal, XWing}
  alias ExOS.SealReader

  @fixture "test/fixtures/exos-seal-v1.json" |> File.read!() |> Jason.decode!()

  setup do
    {public, private} = SealReader.keypair()
    {:ok, public: public, private: private}
  end

  test "opens an envelope sealed by Apple CryptoKit" do
    <<mlkem::binary-size(1184), x25519::binary>> = field("public_key")
    dk = field("mlkem_decapsulation_key")
    # FIPS 203 embeds the encapsulation key in the expanded decapsulation key.
    assert binary_part(dk, 1152, 1184) == mlkem

    <<_::binary-size(64), secret::binary-size(32)>> =
      :crypto.hash_xof(:shake256, field("seed"), 768)

    private = %{mlkem: dk, x25519: secret, x25519_public: x25519}
    context = @fixture["context"]

    assert SealReader.open(private, context, @fixture["envelope"]) == field("plaintext")

    {:ok, ours} = Seal.seal(field("public_key"), context, "sealed by core")
    assert SealReader.open(private, context, ours) == "sealed by core"
  end

  test "round-trips content of any size", %{public: public, private: private} do
    for content <- ["", <<0, 255>>, :crypto.strong_rand_bytes(196_608)] do
      assert {:ok, envelope} = Seal.seal(public, "c", content)
      assert SealReader.open(private, "c", envelope) == content
    end
  end

  test "every envelope has its own encapsulation, nonce and ciphertext", %{public: public} do
    [a, b] =
      for _ <- 1..2 do
        {:ok, envelope} = Seal.seal(public, "c", "same")
        assert ["exos-seal/1", encapsulation, nonce, sealed] = String.split(envelope, ".")
        assert byte_size(Base.url_decode64!(encapsulation, padding: false)) == 1120
        assert byte_size(Base.url_decode64!(nonce, padding: false)) == 12
        [encapsulation, nonce, sealed]
      end

    for {x, y} <- Enum.zip(a, b), do: refute(x == y)
  end

  test "another context, another key or a changed byte does not open", %{
    public: public,
    private: private
  } do
    {:ok, envelope} = Seal.seal(public, "journal/a/1", "secret")
    {_, other} = SealReader.keypair()

    assert SealReader.open(private, "journal/a/2", envelope) == :error
    assert SealReader.open(other, "journal/a/1", envelope) == :error

    for part <- 1..3 do
      changed =
        envelope
        |> String.split(".")
        |> List.update_at(part, &flip_first_byte/1)
        |> Enum.join(".")

      assert SealReader.open(private, "journal/a/1", changed) == :error
    end
  end

  test "refuses classical, truncated and malformed recipients", %{public: public} do
    <<mlkem::binary-size(1184), x25519::binary>> = public

    for invalid <- [
          x25519,
          mlkem,
          binary_part(public, 0, 1215),
          public <> <<0>>,
          # Coefficients at or above the ML-KEM modulus, then a low-order X25519 point.
          :binary.copy(<<255>>, 1184) <> x25519,
          mlkem <> <<0::256>>,
          "",
          nil
        ] do
      assert XWing.encapsulate(invalid) == {:error, :invalid_public_key}
      assert Seal.seal(invalid, "c", "secret") == {:error, :invalid_public_key}
    end
  end

  defp field(name), do: Base.url_decode64!(@fixture[name], padding: false)

  defp flip_first_byte(part) do
    <<byte, rest::binary>> = Base.url_decode64!(part, padding: false)
    Base.url_encode64(<<Bitwise.bxor(byte, 1), rest::binary>>, padding: false)
  end
end
