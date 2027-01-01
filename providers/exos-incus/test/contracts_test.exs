defmodule ExOS.Incus.ContractsTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  alias ExOS.Incus.Application, as: Provider
  alias ExOS.Incus.{Contracts, ScriptedIncus}
  alias ExOS.ProviderKit.{Digest, Fixture}
  alias TamaDEX.Cassette

  test "the bundle has the operations under the names that agents use" do
    directory = Fixture.directory()
    manifest = Provider.package(directory)

    assert %{"provider" => "exos-incus", "operations" => operations} = manifest

    assert Enum.sort(operations) ==
             for(
               name <- ~w(create get list state_get),
               do: %{"operation_id" => "incus_instance_" <> name, "contract_version" => "1"}
             )

    assert manifest["cassette"]["name"] == "opsmaru_incus"

    cassette = Path.join(directory, manifest["cassette"]["file"])
    {:ok, verified} = Cassette.verify(cassette, sha256: manifest["cassette"]["sha256"])
    assert [%{source: "opsmaru_incus"}] = verified.sources
  end

  test "the running provider says the same as its bundle" do
    provider = provider(ScriptedIncus.start())
    {200, _, manifest} = Fixture.request(provider.socket, "GET", "/provider/manifest")
    packaged = Provider.package(Fixture.directory())
    assert Map.take(manifest, Map.keys(packaged)) == packaged
  end

  # ExOS admits a step for a contract version. If this fails after an update of
  # opsmaru_incus, raise the version in `Contracts` together with the digest.
  for {name, digest} <- [
        {"create", "af9bbbc0a3367a30a57f306516194314f64cc23e23c5099d7af835a54c0960c9"},
        {"get", "8b58161b2587e04966e670c42019e11cbcc471da3d7cba3e748fa61246f7e486"},
        {"list", "2651153a79f0014f4eb9cd287fdb13b0789cce0e74c1192c5e5c5cbd51c87499"},
        {"state_get", "c001066df848190c7673454bb58f60cdcae57b24ea8158f2114ab84a194d7d26"}
      ] do
    test "contract version 1 of #{name} keeps its schemas" do
      operation = operation(unquote(name))
      assert operation["x-exos-contract-version"] == "1"

      schemas = [
        operation["requestBody"],
        operation["responses"]["200"],
        operation["x-tama-scopes"]
      ]

      assert Digest.of(schemas) == "sha256:" <> unquote(digest)
    end
  end

  test "each operation declares the project as its namespace" do
    for name <- ~w(create get list state_get) do
      operation = operation(name)
      assert operation["x-exos-namespace"] == "project"
      schema = operation["requestBody"]["content"]["application/json"]["schema"]
      assert schema["properties"]["project"]["type"] == "string"
    end
  end

  test "only the reads are marked as reads, and they say what they leave out" do
    refute Map.has_key?(operation("create"), "x-exos-effects")

    for name <- ~w(get list state_get) do
      operation = operation(name)
      assert operation["x-exos-effects"] == "read_only"
      assert operation["x-tama-scopes"] == ["incus.read"]
      assert operation["x-tama-bounds"]["max_output_bytes"] == 262_144

      for text <- ["security.", "ipv6.address", "`omitted`", "may hold secrets"],
          do: assert(name == "state_get" or operation["description"] =~ text)
    end
  end

  defp operation(name),
    do: Contracts.document()["paths"]["/operations/incus_instance_" <> name]["post"]
end
