defmodule ExOS.ProviderKit.BundleTest do
  use ExUnit.Case, async: true
  import ExOS.ProviderKit.Fixture, only: [directory: 0, provider: 0, request: 3]
  alias ExOS.ProviderKit.{Bundle, Digest, TestHandler}

  @identity [provider: "test-provider", version: "1.2.3"]
  @operation ["paths", "/operations/thing_create", "post"]

  test "the manifest describes the provider and pins its cassette" do
    directory = directory()
    assert {:ok, manifest} = Bundle.build(TestHandler.contracts(), directory, @identity)

    assert %{
             "provider" => "test-provider",
             "version" => "1.2.3",
             "protocols" => ["exos-provider/1"],
             "operations" => [
               %{"operation_id" => "thing_create", "contract_version" => "2"},
               %{"operation_id" => "thing_get", "contract_version" => "2"}
             ]
           } = manifest

    cassette = File.read!(Path.join(directory, "cassette.sqlite3"))

    assert manifest["cassette"]["sha256"] ==
             Base.encode16(:crypto.hash(:sha256, cassette), case: :lower)

    assert Jason.decode!(File.read!(Path.join(directory, "manifest.json"))) == manifest

    # The same contracts give the same cassette digest.
    {:ok, again} = Bundle.build(TestHandler.contracts(), directory(), @identity)
    assert again["cassette"]["digest"] == manifest["cassette"]["digest"]
  end

  test "the live manifest adds the binding and the guard" do
    provider = provider()
    built = Jason.decode!(File.read!(Path.join(provider.directory, "manifest.json")))
    assert {200, _, live} = request(provider.socket, "GET", "/provider/manifest")

    assert {%{"target" => "host-1", "generation" => "7", "guard" => <<_::binary-size(24)>>},
            ^built} =
             Map.split(live, ~w(target generation guard))
  end

  test "an operation without a contract version is not packaged" do
    contracts =
      pop_in(TestHandler.contracts(), @operation ++ ["x-exos-contract-version"]) |> elem(1)

    assert {:error, :missing_contract_version} = Bundle.build(contracts, directory(), @identity)
  end

  test "a read-only operation is packaged only with a bound of at most 256 KiB" do
    operation = ["paths", "/operations/thing_get", "post"]
    bounds = operation ++ ["x-tama-bounds"]

    build = fn path, value ->
      Bundle.build(put_in(TestHandler.contracts(), path, value), directory(), @identity)
    end

    assert {:ok, _} = build.(bounds, %{"max_output_bytes" => 262_144})

    for {path, value} <- [
          {bounds, %{"max_output_bytes" => 262_145}},
          {bounds, %{"max_output_bytes" => 0}},
          {bounds, %{"max_items" => 1}},
          {operation ++ ["x-exos-effects"], "read-only"},
          {operation ++ ["x-exos-effects"], nil}
        ] do
      assert {:error, :invalid_effects} = build.(path, value)
    end
  end

  test "an operation is packaged only if it declares its namespace as it has to be" do
    text = %{"type" => "string"}

    build = fn name, properties, field ->
      operation = ["paths", "/operations/" <> name, "post"]

      input = %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => properties
      }

      body = %{"required" => true, "content" => %{"application/json" => %{"schema" => input}}}

      TestHandler.contracts()
      |> put_in(operation ++ ["requestBody"], body)
      |> put_in(operation ++ ["x-exos-namespace"], field)
      |> Bundle.build(directory(), @identity)
    end

    for name <- ["thing_create", "thing_get"] do
      for field <- ["project", "site"],
          do: assert({:ok, _} = build.(name, %{field => text}, field))

      for {properties, field} <- [
            # Not there, no name, no string, or not at the top level.
            {%{"site" => text}, "other"},
            {%{"site" => text}, 1},
            {%{"site" => text}, ["site"]},
            {%{"site" => %{"type" => "integer"}}, "site"},
            {%{"project" => %{"type" => "integer"}}, "project"},
            {%{"site" => %{"type" => ["string", "null"]}}, "site"},
            {%{"site" => true}, "site"},
            {%{"at" => %{"type" => "object", "properties" => %{"site" => text}}}, "site"},
            # An input `project` is always the namespace, whatever its type.
            {%{"project" => text}, nil},
            {%{"project" => text, "site" => text}, "site"},
            {%{"project" => %{"type" => "integer"}}, nil}
          ] do
        assert {properties, field, {:error, :invalid_namespace}} ==
                 {properties, field, build.(name, properties, field)}
      end

      mark = ["paths", "/operations/" <> name, "post", "x-exos-namespace"]
      {_, missing} = pop_in(TestHandler.contracts(), mark)
      assert {:error, :invalid_namespace} = Bundle.build(missing, directory(), @identity)
    end

    # Only a read can have none.
    assert {:ok, _} = build.("thing_get", %{"site" => text}, nil)
    assert {:error, :invalid_namespace} = build.("thing_create", %{"site" => text}, nil)

    # The effects of a plan use these names for something else.
    for field <- ~w(image instance_type profiles networks config devices limits) do
      assert {:ok, _} = build.("thing_get", %{field => text}, field)

      assert {field, {:error, :invalid_namespace}} ==
               {field, build.("thing_create", %{field => text}, field)}
    end
  end

  test "a destructive operation cannot be marked as read-only" do
    destructive = fn name ->
      path = ["paths", "/operations/" <> name, "post", "x-tama-destructive"]
      Bundle.build(put_in(TestHandler.contracts(), path, true), directory(), @identity)
    end

    assert {:error, :invalid_effects} = destructive.("thing_get")
    # Without the mark it is an ordinary write.
    assert {:ok, _} = destructive.("thing_create")
  end

  test "a bundle that differs from the running code is refused" do
    directory = directory()
    {:ok, _} = Bundle.build(TestHandler.contracts(), directory, @identity)
    assert %Bundle{} = Bundle.load!(TestHandler.contracts(), directory, @identity)

    schema = @operation ++ ["requestBody", "content", "application/json", "schema", "required"]
    looser = put_in(TestHandler.contracts(), schema, [])
    read = ["paths", "/operations/thing_get", "post"]
    unmarked = TestHandler.contracts() |> pop_in(read ++ ["x-exos-effects"]) |> elem(1)
    everywhere = put_in(TestHandler.contracts(), read ++ ["x-exos-namespace"], nil)
    newer = put_in(TestHandler.contracts(), @operation ++ ["x-exos-contract-version"], "3")

    for {contracts, identity} <- [
          {looser, @identity},
          {newer, @identity},
          {unmarked, @identity},
          {everywhere, @identity},
          {TestHandler.contracts(), Keyword.put(@identity, :version, "1.2.4")},
          {TestHandler.contracts(), Keyword.put(@identity, :provider, "other")}
        ] do
      assert_raise ArgumentError, fn -> Bundle.load!(contracts, directory, identity) end
    end

    File.write!(Path.join(directory, "cassette.sqlite3"), "x", [:append])

    assert_raise ArgumentError, fn ->
      Bundle.load!(TestHandler.contracts(), directory, @identity)
    end
  end

  test "a digest depends on the content and not on key order" do
    # Computed independently: printf '{"a":[1,"é"],"b":{"c":null}}' | shasum -a 256
    assert Digest.of(%{"b" => %{"c" => nil}, "a" => [1, "é"]}) ==
             "sha256:01c3d8c167a1d353c21737cbd02a86a36a16c0a567182a322942a347aa3bbac3"
  end
end
