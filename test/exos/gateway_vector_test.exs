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

  test "OpenSSL and Teals bind an end record to the assertion ID, length and digest", %{
    key: key,
    vector: v,
    public: public
  } do
    body = decode(v["body"])
    digest = :crypto.hash(:sha256, body)
    id = Jason.decode!(v["canonical_payload"])["id"]
    received = {byte_size(body), digest}

    assert {^received, signature} = end_record(v, "valid")
    assert signed?(public, id, received, signature)

    {:ok, fresh} = MLDSA65.sign(key, message(id, received))
    assert signed?(public, id, received, fresh)

    <<first, rest::binary>> = signature
    refute signed?(public, id, received, <<Bitwise.bxor(first, 1), rest::binary>>)

    # Validly signed, so a receiver must compare them with the bytes it received.
    {length, _} = received
    assert {{wrong_length, ^digest} = claimed, signature} = end_record(v, "wrong_length")
    assert wrong_length != length
    assert signed?(public, id, claimed, signature)
    refute signed?(public, id, received, signature)

    assert {{^length, changed_digest} = claimed, signature} = end_record(v, "changed_digest")
    assert changed_digest != digest
    assert signed?(public, id, claimed, signature)
    refute signed?(public, id, received, signature)

    # It matches the bytes, so only the signature shows that it is for another assertion.
    assert v["other_assertion_id"] != id
    assert {^received, signature} = end_record(v, "other_assertion")
    assert signed?(public, v["other_assertion_id"], received, signature)
    refute signed?(public, id, received, signature)
  end

  # The layout in the `gateway-assertions` capability: 3,365 bytes in all.
  defp end_record(vector, name) do
    record = decode(vector["end_records"][name])
    assert byte_size(record) == 3_365

    assert <<"exos-body-end/1", 0, length::unsigned-big-64, digest::binary-32,
             signature::binary-3_309>> = record

    {{length, digest}, signature}
  end

  defp message(id, {length, digest}),
    do: Assertion.body_end_message(id, length, Base.encode16(digest, case: :lower))

  # Teals and OTP must agree.
  defp signed?(public, id, claimed, signature) do
    message = message(id, claimed)
    valid = MLDSA65.verify(public, message, signature) == :ok
    assert :crypto.verify(:mldsa65, :none, message, signature, public) == valid
    valid
  end

  defp decode(bytes), do: Base.url_decode64!(bytes, padding: false)
end
