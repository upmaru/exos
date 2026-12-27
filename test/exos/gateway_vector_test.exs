defmodule ExOS.GatewayVectorTest do
  use ExUnit.Case, async: true

  alias ExOS.{Assertion, CanonicalJSON}
  alias ExOS.Assertion.Headers
  alias ExOS.Gateway.Seed
  alias Teals.MLDSA65

  setup do
    vector =
      Path.expand("../fixtures/gateway-assertion-v1.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    {:ok, seed} = Seed.parse(vector["seed"])
    {:ok, key} = MLDSA65.load_key(decode(vector["test_private_pkcs8_der"]))
    {:ok, public} = MLDSA65.public_key(key)
    {:ok, vector: vector, seed: seed, key: key, public: public}
  end

  test "OpenSSL and Teals verify the same canonical assertion", %{
    vector: v,
    seed: seed,
    key: key,
    public: public
  } do
    {:ok, decoded} = Assertion.decode(v["assertion"])
    assert decoded.payload == v["canonical_payload"]
    message = "exos-assertion/1" <> <<0>> <> decoded.payload
    assert :crypto.verify(:mldsa65, :none, message, decoded.signature, public)
    claims = Jason.decode!(decoded.payload)
    assert CanonicalJSON.encode!(claims) == decoded.payload
    assert {:ok, assertion} = Assertion.verify(decoded, seed)
    assert {:ok, %{public_key: ^public}} = Seed.key(seed, assertion.gateway, assertion.key_id)
    headers = for [name, value] <- v["headers"], do: {name, value}
    assert Headers.sha256(headers) == assertion.headers_sha256

    # Signatures can be randomized. Compare the verified claims.
    {:ok, fresh} = Assertion.decode(Assertion.sign(claims, key))
    assert {:ok, again} = Assertion.verify(fresh, seed)
    assert %{again | sha256: assertion.sha256} == assertion
    assert :crypto.verify(:mldsa65, :none, message, fresh.signature, public)

    assert {:error, :signature_invalid} =
             Assertion.verify(%{fresh | payload: fresh.payload <> " "}, seed)

    {:ok, altered} = Assertion.decode(v["invalid_assertion"])
    assert {:error, :signature_invalid} = Assertion.verify(altered, seed)
  end

  test "OpenSSL and Teals bind trailers to the assertion ID, length and digest", %{
    key: key,
    vector: v,
    public: public
  } do
    body = decode(v["body"])
    trailers = v["trailers"]
    digest = Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    assert trailers["exos-body-length"] == Integer.to_string(byte_size(body))
    assert trailers["exos-body-sha256"] == digest
    signature = decode(trailers["exos-body-signature"])
    id = Jason.decode!(v["canonical_payload"])["id"]
    message = Assertion.body_trailer_message(id, byte_size(body), digest)

    other =
      Assertion.body_trailer_message(v["invalid_trailer_assertion_id"], byte_size(body), digest)

    changed_length = Assertion.body_trailer_message(id, byte_size(body) + 1, digest)

    changed_digest =
      Assertion.body_trailer_message(id, byte_size(body), String.duplicate("0", 64))

    {:ok, fresh} = MLDSA65.sign(key, message)

    for sig <- [signature, fresh] do
      assert :ok = MLDSA65.verify(public, message, sig)
      assert :crypto.verify(:mldsa65, :none, message, sig, public)

      for altered <- [other, changed_length, changed_digest] do
        assert {:error, :invalid_signature} = MLDSA65.verify(public, altered, sig)
        refute :crypto.verify(:mldsa65, :none, altered, sig, public)
      end
    end

    <<first, rest::binary>> = signature
    corrupted = <<Bitwise.bxor(first, 1), rest::binary>>
    assert {:error, :invalid_signature} = MLDSA65.verify(public, message, corrupted)
  end

  defp decode(bytes), do: Base.url_decode64!(bytes, padding: false)
end
