defmodule ExOS.IncusAccess.VectorTest do
  use ExUnit.Case, async: true

  alias ExOS.CanonicalJSON
  alias ExOS.IncusAccess.{AccessList, Authority}
  alias Teals.MLDSA65

  @now 1_800_000_000_000

  @moduletag :tmp_dir

  # Hosts that sign lists run their signer against the same file.
  setup %{tmp_dir: tmp} do
    vector = JSON.decode!(File.read!("test/fixtures/access-list-v1.json"))
    seed = Path.join(tmp, "seed.json")
    File.write!(seed, JSON.encode!(vector["seed"]))
    {:ok, authority} = Authority.load(seed, vector["gateway"])
    der = Base.url_decode64!(vector["test_private_pkcs8_der"], padding: false)
    {:ok, private} = MLDSA65.load_key(der)
    {:ok, vector: vector, authority: authority, private: private}
  end

  test "lists signed by OpenSSL are accepted, and signed here in the same form", context do
    %{vector: vector, authority: authority} = context
    assert [_, _, _] = vector["accepted"]

    for %{"canonical_payload" => payload, "list" => text} <- vector["accepted"] do
      claims = JSON.decode!(payload)
      assert CanonicalJSON.encode!(claims) == payload
      assert {:ok, list} = accept(text, vector, authority)
      assert list.projects == claims["projects"]

      # Signatures can be randomized, so only the payload has to be the same.
      signed = AccessList.sign(claims, context.private)
      assert {:ok, ^list} = accept(signed, vector, authority)

      ["v1", encoded, signature] = String.split(signed, ".")
      assert encoded == Base.url_encode64(payload, padding: false)
      signature = Base.url_decode64!(signature, padding: false)
      message = "exos-incus-access/1" <> <<0>> <> payload
      assert :crypto.verify(:mldsa65, :none, message, signature, hd(authority.keys).public_key)
    end
  end

  test "each refused list has its reason", %{vector: vector, authority: authority} do
    assert [_ | _] = vector["refused"]

    for %{"name" => name, "reason" => reason, "list" => text} <- vector["refused"] do
      assert {:error, found} = accept(text, vector, authority)
      assert to_string(found) == reason, name
    end
  end

  defp accept(text, vector, authority),
    do: AccessList.accept(text, authority, vector["start"], nil, @now)
end
