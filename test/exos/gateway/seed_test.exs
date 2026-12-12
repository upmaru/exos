defmodule ExOS.Gateway.SeedTest do
  use ExUnit.Case, async: true

  import ExOS.GatewayFixtures
  alias ExOS.Gateway.{Keys, Seed}

  setup do
    {public, _} = keypair()
    {:ok, public: public}
  end

  test "parses the host identity, targets and keys", %{public: public} do
    document = seed_document([{"macus", [{"k1", public, %{"not_after" => 10}}]}])
    assert {:ok, seed} = Seed.parse(document)
    assert seed.host_id == host_id()
    assert seed.domain == "macus.internal"
    assert seed.targets == [host_id()]
    assert {:ok, %Seed.Key{public_key: ^public, not_after: 10}} = Seed.key(seed, "macus", "k1")
    assert Seed.key(seed, "macus", "k2") == :error
  end

  test "defaults the targets to the host ID", %{public: public} do
    document = seed_document([{"macus", [{"k1", public, %{}}]}]) |> Map.delete("targets")
    assert {:ok, %Seed{targets: ["exos-vz-1"]}} = Seed.parse(document)
  end

  test "rotation rejects the whole seed for a legacy or noncanonical public key", %{
    public: public
  } do
    encoded = Base.url_encode64(public, padding: false)
    assert byte_size(encoded) == 2603
    # The last character has two unused bits. Changing one must be rejected
    # even if a permissive decoder yields the same public key.
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    {index, 1} = :binary.match(alphabet, String.last(encoded))
    alternate = binary_part(encoded, 0, 2602) <> binary_part(alphabet, index + 1, 1)
    legacy = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    for invalid <- [legacy, encoded <> "=", alternate, nil, 123] do
      keys = [{"old", public, %{}}, {"new", public, %{"public_key" => invalid}}]
      assert Seed.parse(seed_document([{"macus", keys}])) == {:error, :invalid}
    end
  end

  @tag :tmp_dir
  test "non-string keys disable admission without crashing startup or reload", %{
    public: public,
    tmp_dir: dir
  } do
    path = Path.join(dir, "seed.json")
    on_exit(fn -> File.rm(path) end)

    for invalid <- [nil, 123] do
      document = seed_document([{"macus", [{"k1", public, %{"public_key" => invalid}}]}])
      File.write!(path, Jason.encode!(document))
      {:ok, server} = GenServer.start_link(Keys, path)
      assert GenServer.call(server, :current) == {:error, :invalid}
      assert GenServer.call(server, :reload) == {:error, :invalid}
      GenServer.stop(server)
    end
  end

  test "refuses invalid documents", %{public: public} do
    key = {"k1", public, %{}}

    for document <- [
          seed_document([{"macus", [key]}], %{"version" => 2}),
          seed_document([{"macus", [key]}], %{"domain" => "Macus.Internal"}),
          seed_document([{"macus", [key]}], %{"targets" => []}),
          seed_document([{"macus", [key, key]}]),
          seed_document([{"macus", [key]}, {"macus", [{"k2", public, %{}}]}]),
          seed_document([{"macus", [{"k1", binary_part(public, 0, 31), %{}}]}]),
          seed_document([{"macus", [{"k1", public, %{"not_before" => 5, "not_after" => 4}}]}]),
          seed_document([{"bad id", [key]}]),
          seed_document([{"macus", []}])
        ] do
      assert Seed.parse(document) == {:error, :invalid}
    end
  end

  test "reports a missing, unreadable or invalid file" do
    dir = Path.join(System.tmp_dir!(), "exos-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    assert Seed.load(nil) == {:error, :no_seed}
    assert Seed.load(Path.join(dir, "absent.json")) == {:error, :no_seed}
    assert Seed.load(dir) == {:error, :unreadable}
    File.write!(Path.join(dir, "bad.json"), "[1]")
    assert Seed.load(Path.join(dir, "bad.json")) == {:error, :invalid}
  end

  test "a key is valid only inside its window", %{public: public} do
    key = %Seed.Key{public_key: public, not_before: 10, not_after: 20}
    refute Seed.Key.valid_at?(key, 9)
    assert Seed.Key.valid_at?(key, 10)
    assert Seed.Key.valid_at?(key, 20)
    refute Seed.Key.valid_at?(key, 21)
    assert Seed.Key.valid_at?(%Seed.Key{public_key: public}, 0)
  end
end
