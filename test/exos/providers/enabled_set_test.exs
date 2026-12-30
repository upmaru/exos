defmodule ExOS.Providers.EnabledSetTest do
  use ExUnit.Case, async: true

  alias ExOS.ProviderFixture
  alias ExOS.Providers.{Bundle, EnabledSet}

  @id "exos-test"

  setup do
    {:ok, root: ProviderFixture.directory()}
  end

  defp entry(root), do: EnabledSet.entry(ProviderFixture.enabled(root), @id)

  test "a host without the directory has no providers", %{root: root} do
    assert {:ok, %{}} == EnabledSet.load(Path.join(root, "missing"))
    File.write!(Path.join(root, "file"), "")
    assert {:error, :enotdir} = EnabledSet.load(Path.join(root, "file"))
  end

  test "one invalid entry leaves the others", %{root: root} do
    ProviderFixture.enable(root, @id)
    ProviderFixture.write(root, "exos-broken", "{")
    File.write!(Path.join(ProviderFixture.enabled(root), "README"), "")

    assert {:ok, set} = EnabledSet.load(ProviderFixture.enabled(root))
    assert Map.keys(set) == ["exos-broken", @id]
    assert set["exos-broken"] == {:error, :invalid_entry}
    assert {:ok, %{provider: @id, target: "host-1", generation: "7"}} = set[@id]
  end

  test "an entry has exactly the expected form", %{root: root} do
    valid = ProviderFixture.enable(root, @id)
    assert {:ok, _} = entry(root)
    ProviderFixture.write(root, @id, %{valid | "manifest" => nil, "cassette" => nil})
    assert {:ok, %{manifest: nil, label: nil}} = entry(root)
    ProviderFixture.write(root, @id, %{valid | "label" => "docker"})
    assert {:ok, %{label: "docker"}} = entry(root)

    for change <- [
          %{"provider" => "exos-other"},
          %{"version" => nil},
          %{"version" => ""},
          %{"target" => "a b"},
          %{"generation" => 7},
          %{"generation" => "x"},
          %{"label" => ""},
          %{"label" => "Docker"},
          %{"label" => "docker.x"},
          %{"label" => "docker\n"},
          %{"label" => 1},
          %{"socket" => "http.sock"},
          %{"socket" => "/" <> String.duplicate("a", 103)},
          %{"socket" => "/a\0b"},
          %{"manifest" => nil},
          %{"cassette" => nil},
          %{"cassette" => "cassette.sqlite3"},
          %{"more" => 1}
        ] do
      ProviderFixture.write(root, @id, Map.merge(valid, change))
      assert {change, {:error, :invalid_entry}} == {change, entry(root)}
    end

    ProviderFixture.write(root, @id, Map.delete(valid, "label"))
    assert {:error, :invalid_entry} = entry(root)
    ProviderFixture.write(root, @id, Jason.encode!(valid) <> String.duplicate(" ", 65_536))
    assert {:error, :invalid_entry} = entry(root)
  end

  test "an ID that NixOS refuses enables nothing", %{root: root} do
    for id <- ["exos", "caddy", "exos-", "exos-A", "exos-" <> String.duplicate("a", 27)] do
      valid = ProviderFixture.enable(root, id, cassette: "fixture")

      assert {id, {:error, :invalid_entry}} ==
               {id, EnabledSet.entry(ProviderFixture.enabled(root), id)}

      assert valid["provider"] == id
    end
  end

  describe "the packaged files" do
    test "give the contracts of all operations", %{root: root} do
      ProviderFixture.enable(root, @id)
      {:ok, entry} = entry(root)
      assert {:ok, bundle} = Bundle.load(entry)
      assert Map.keys(bundle.contracts) == ["thing_create", "thing_get"]

      read = bundle.contracts["thing_get"]
      assert {read.effects, read.max_result_bytes} == {:read_only, 262_144}
      assert {read.contract_version, read.permissions} == {"1", ["thing.use"]}
      # Core's own capabilities cannot have these.
      assert read.input_schema["properties"]["name"]["pattern"] == "^[a-z]+$"

      assert read.input_schema["properties"]["options"]["properties"]["kind"]["enum"] ==
               ["one", "two"]

      planned = bundle.contracts["thing_create"]
      assert {planned.effects, planned.max_result_bytes} == {:planned, nil}
    end

    test "are refused when they do not agree", %{root: root} do
      for {change, reason} <- [
            {&Map.put(&1, "provider", "exos-other"), :provider_mismatch},
            {&Map.put(&1, "version", "1.2.4"), :provider_mismatch},
            {&Map.put(&1, "protocols", ["exos-provider/2"]), :unsupported_protocol},
            {&Map.put(&1, "protocols", "exos-provider/1"), :invalid_manifest},
            {&Map.put(&1, "cassette", nil), :invalid_manifest},
            {&put_in(&1, ["cassette", "sha256"], "abc"), :invalid_manifest},
            {&put_in(&1, ["cassette", "sha256"], String.duplicate("0", 64)), :cassette_mismatch},
            {&put_in(&1, ["cassette", "digest"], String.duplicate("0", 64)), :cassette_mismatch},
            {&put_in(&1, ["cassette", "name"], "other"), :cassette_mismatch},
            {&Map.put(&1, "operations", []), :operations_mismatch},
            {&Map.update!(&1, "operations", fn [one | _] -> [one] end), :operations_mismatch},
            {&Map.update!(&1, "operations", fn [one | rest] -> [one, one | rest] end),
             :operations_mismatch},
            {&put_in(&1, ["operations", Access.at(0), "contract_version"], "2"),
             :operations_mismatch}
          ] do
        ProviderFixture.enable(root, @id) |> ProviderFixture.repackage(change)
        {:ok, entry} = entry(root)
        assert {:error, reason} == Bundle.load(entry)
      end
    end

    test "are refused when one is missing or changed", %{root: root} do
      ProviderFixture.enable(root, @id)
      {:ok, entry} = entry(root)
      File.write!(entry.cassette, "x", [:append])
      assert {:error, :cassette_mismatch} = Bundle.load(entry)
      File.rm!(entry.cassette)
      assert {:error, :invalid_cassette} = Bundle.load(entry)
      File.write!(entry.manifest, "[]")
      assert {:error, :invalid_manifest} = Bundle.load(entry)
      File.rm!(entry.manifest)
      assert {:error, :invalid_manifest} = Bundle.load(entry)
    end

    test "are refused for one contract that breaks core's rules", %{root: root} do
      long = ProviderFixture.input(%{"type" => "string", "pattern" => String.duplicate("a", 257)})
      too_long = Map.merge(ProviderFixture.read(), long)

      for {id, marks} <- [
            # IDs with a dot belong to ExOS.
            {"thing.get", ProviderFixture.read()},
            {"thing_get", %{"x-exos-contract-version" => nil}},
            {"thing_get", %{"x-exos-contract-version" => "a b"}},
            {"thing_get", ProviderFixture.read(262_145)},
            {"thing_get", %{"x-exos-effects" => "read_only"}},
            {"thing_get", %{"x-exos-effects" => "readonly"}},
            {"thing_get", Map.put(ProviderFixture.read(), "x-tama-destructive", true)},
            {"thing_get", %{"x-tama-scopes" => ["Thing.Use"]}},
            # Valid for the profile, but longer than core accepts.
            {"thing_get", too_long}
          ] do
        ProviderFixture.enable(root, @id, operations: [{"thing_ok", %{}}, {id, marks}])
        {:ok, entry} = entry(root)
        assert {marks, {:error, {:invalid_contract, id}}} == {marks, Bundle.load(entry)}
      end
    end

    test "are refused for a namespace that is not declared as it has to be", %{root: root} do
      text = %{"type" => "string"}
      number = %{"type" => "integer"}
      inner = %{"type" => "object", "properties" => %{"site" => text}}
      input = &ProviderFixture.input(&1, [], &2)
      write = & &1
      read = &Map.merge(ProviderFixture.read(), &1)

      load = fn marks ->
        ProviderFixture.enable(root, @id, operations: [{"thing_get", marks}])
        {:ok, entry} = entry(root)
        Bundle.load(entry)
      end

      for kind <- [read, write], field <- ["project", "site"] do
        assert {:ok, bundle} = load.(kind.(input.(%{field => text}, field)))
        assert bundle.contracts["thing_get"].namespace_field == field
      end

      assert {:ok, bundle} = load.(read.(input.(%{"site" => text}, nil)))
      assert bundle.contracts["thing_get"].namespace_field == nil

      # A write has to have one, and not under a name that the effects of a plan use.
      used = ~w(image instance_type profiles networks config devices limits)
      for field <- used, do: assert({:ok, _} = load.(read.(input.(%{field => text}, field))))
      refused = for field <- used, do: write.(input.(%{field => text}, field))
      refused = [write.(input.(%{"site" => text}, nil)) | refused]

      refused =
        refused ++
          for kind <- [read, write],
              {properties, field} <- [
                # Not there, no name, no string, or not at the top level.
                {%{"site" => text}, "other"},
                {%{"site" => text}, 1},
                {%{"site" => text}, ["site"]},
                {%{"site" => number}, "site"},
                {%{"project" => number}, "project"},
                {%{"site" => %{"type" => ["string", "null"]}}, "site"},
                {%{"site" => true}, "site"},
                {%{"where" => inner}, "site"},
                # An input `project` is always the namespace, whatever its type.
                {%{"project" => text}, nil},
                {%{"project" => text, "site" => text}, "site"},
                {%{"project" => number}, nil}
              ],
              do: kind.(input.(properties, field))

      # Without a declaration nobody knows.
      missing = for kind <- [read, write], do: kind.(input.(%{"site" => text}, :missing))

      for marks <- refused ++ missing,
          do: assert({marks, {:error, {:invalid_contract, "thing_get"}}} == {marks, load.(marks)})
    end
  end
end
