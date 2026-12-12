defmodule ExOS.AssertionTest do
  use ExUnit.Case, async: true

  import ExOS.GatewayFixtures
  alias ExOS.{Assertion, CanonicalJSON}
  alias ExOS.Gateway.Seed
  alias Teals.MLDSA65

  setup do
    {public, private} = keypair()
    {:ok, public: public, private: private, seed: seed(public)}
  end

  defp header(payload, signature) do
    "v1." <>
      Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(signature, padding: false)
  end

  defp signed_header(payload, private) do
    {:ok, signature} = MLDSA65.sign(private, "exos-assertion/1" <> <<0>> <> payload)
    header(payload, signature)
  end

  describe "envelope" do
    test "a well-formed assertion decodes and verifies", %{private: private, seed: seed} do
      claims =
        claims(%{
          "tls_client_sha256" => String.duplicate("ab", 32),
          "api_version" => "1",
          "generation" => 3
        })

      value = Assertion.sign(claims, private)

      assert {:ok, unverified} = Assertion.decode(value)
      assert {:ok, %Assertion{} = assertion} = Assertion.verify(unverified, seed)
      assert assertion.principal == "owner"
      assert assertion.body == %{length: 0, sha256: Assertion.empty_sha256()}
      assert assertion.tls_client_sha256 == String.duplicate("ab", 32)
      assert assertion.generation == 3

      payload = CanonicalJSON.encode!(claims)
      assert assertion.sha256 == :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)
    end

    test "a missing header is assertion_missing" do
      assert Assertion.decode(nil) == {:error, :assertion_missing}
    end

    test "a duplicate key is malformed even when signed", %{private: private} do
      payload =
        CanonicalJSON.encode!(claims())
        |> String.replace(~s("principal":"owner"), ~s("principal":"agent","principal":"owner"))

      assert Assertion.decode(signed_header(payload, private)) == {:error, :assertion_malformed}
    end

    test "non-canonical numbers and spacing are malformed even when signed", %{private: private} do
      payload = CanonicalJSON.encode!(claims())
      deadline = claims()["deadline"]

      for altered <- [
            String.replace(payload, ~s("body":), ~s("body": )),
            Regex.replace(~r/"deadline":\d+/, payload, ~s("deadline":#{deadline}.0)),
            Regex.replace(~r/"deadline":\d+/, payload, ~s("deadline":1.7e12))
          ] do
        assert Assertion.decode(signed_header(altered, private)) == {:error, :assertion_malformed}
      end
    end

    test "unknown, missing and out-of-grammar fields are malformed", %{private: private} do
      for claims <- [
            claims(%{"role" => "admin"}),
            Map.delete(claims(), "audience"),
            claims(%{"scopes" => ["workloads.read", "docker.engine"]}),
            claims(%{"scopes" => ["docker.engine", "docker.engine"]}),
            claims(%{
              "body" => %{"length" => 8 * 1024 * 1024, "sha256" => Assertion.empty_sha256()}
            }),
            claims(%{"body" => %{"streamed" => false}}),
            claims(%{"id" => "short"}),
            claims(%{"host" => "Docker.macus.internal"}),
            claims(%{"path" => "containers/json"}),
            claims(%{"method" => "get"}),
            claims(%{"principal" => "owner name"}),
            claims(%{"headers_sha256" => "ABC"}),
            claims(%{"deadline" => -1})
          ] do
        assert Assertion.decode(Assertion.sign(claims, private)) == {:error, :assertion_malformed}
      end
    end

    test "a streamed body is accepted", %{private: private} do
      value = Assertion.sign(claims(%{"body" => %{"streamed" => true}}), private)
      assert {:ok, %{assertion: %Assertion{body: :streamed}}} = Assertion.decode(value)
    end

    test "other prefixes, bad base64, short signatures and oversized values are malformed", %{
      private: private
    } do
      value = Assertion.sign(claims(), private)
      [_, payload, signature] = String.split(value, ".")

      for bad <- [
            "v2." <> payload <> "." <> signature,
            "v1." <> payload <> "=." <> signature,
            "v1." <> payload <> "." <> binary_part(signature, 0, 40),
            "v1." <> payload <> "." <> signature <> ".x",
            "v1." <> payload,
            "v1." <> String.duplicate("A", 20_480) <> "." <> signature
          ] do
        assert Assertion.decode(bad) == {:error, :assertion_malformed}
      end
    end
  end

  describe "signatures" do
    test "a forged signature is signature_invalid", %{seed: seed} do
      {_, other} = keypair()
      {:ok, unverified} = Assertion.decode(Assertion.sign(claims(), other))
      assert Assertion.verify(unverified, seed) == {:error, :signature_invalid}
    end

    test "an altered payload is signature_invalid", %{private: private, seed: seed} do
      [_, _, signature] = String.split(Assertion.sign(claims(), private), ".")
      altered = CanonicalJSON.encode!(claims(%{"principal" => "agent"}))
      value = "v1." <> Base.url_encode64(altered, padding: false) <> "." <> signature
      {:ok, unverified} = Assertion.decode(value)
      assert Assertion.verify(unverified, seed) == {:error, :signature_invalid}
    end

    test "a signature without the domain prefix is signature_invalid", %{
      private: private,
      seed: seed
    } do
      payload = CanonicalJSON.encode!(claims())
      {:ok, signature} = MLDSA65.sign(private, payload)
      value = header(payload, signature)
      {:ok, unverified} = Assertion.decode(value)
      assert Assertion.verify(unverified, seed) == {:error, :signature_invalid}
    end

    test "an unknown gateway or key ID is unknown_key", %{private: private, seed: seed} do
      for claims <- [claims(%{"key_id" => "k2"}), claims(%{"gateway" => "opsmaru"})] do
        {:ok, unverified} = Assertion.decode(Assertion.sign(claims, private))
        assert Assertion.verify(unverified, seed) == {:error, :unknown_key}
      end
    end

    test "rotation: both keys verify during the overlap, then the old key is unknown" do
      {old_public, old_private} = keypair()
      {new_public, new_private} = keypair()
      now = now()

      {:ok, seed} =
        Seed.parse(
          seed_document([
            {"macus",
             [
               {"2026-12-a", old_public, %{"not_after" => now + 1_000}},
               {"2027-06-a", new_public, %{"not_before" => now - 1_000}}
             ]}
          ])
        )

      for {key_id, private} <- [{"2026-12-a", old_private}, {"2027-06-a", new_private}] do
        {:ok, unverified} =
          Assertion.decode(Assertion.sign(claims(%{"key_id" => key_id}), private))

        assert {:ok, _} = Assertion.verify(unverified, seed)
      end

      later =
        claims(%{"key_id" => "2026-12-a", "issued_at" => now + 2_000, "deadline" => now + 60_000})

      {:ok, unverified} = Assertion.decode(Assertion.sign(later, old_private))
      assert Assertion.verify(unverified, seed) == {:error, :unknown_key}
    end
  end

  test "the body trailer message is domain-separated and bound to the assertion ID" do
    assert Assertion.body_trailer_message("abcdefghijklmnop", 12, "ff") ==
             "exos-body/1" <> <<0>> <> "abcdefghijklmnop" <> <<0>> <> "12" <> <<0>> <> "ff"
  end
end
