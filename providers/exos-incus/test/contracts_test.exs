defmodule ExOS.Incus.ContractsTest do
  use ExUnit.Case, async: true
  import ExOS.Incus.Fixture
  alias ExOS.Incus.Application, as: Provider
  alias ExOS.Incus.{Contracts, ScriptedIncus}
  alias ExOS.Provider.{Digest, Fixture}
  alias TamaDEX.Cassette

  test "the bundle has one operation, under the name that agents use" do
    directory = Fixture.directory()
    manifest = Provider.package(directory)
    operation = %{"operation_id" => "incus_instance_create", "contract_version" => "1"}

    assert %{"provider" => "exos-incus", "operations" => [^operation]} = manifest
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
  test "contract version 1 keeps its schemas" do
    %{"post" => operation} = Contracts.document()["paths"]["/operations/incus_instance_create"]
    assert operation["x-exos-contract-version"] == "1"

    schemas = [
      operation["requestBody"],
      operation["responses"]["200"],
      operation["x-tama-scopes"]
    ]

    assert Digest.of(schemas) ==
             "sha256:af9bbbc0a3367a30a57f306516194314f64cc23e23c5099d7af835a54c0960c9"
  end
end
